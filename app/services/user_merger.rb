# Folds one account into another: everything `from` owns or took part in moves
# onto `into`, the two accounts' sign-in identities and profile become one, and
# `from` is kept as a deactivated record (User#deprecated?): it can no longer
# sign in, and is otherwise left as it is. Internal and irreversible — there
# is no API for it; run it from a console or runner as
# `into.merge_account(from, ...)` (User).
#
# Choices. Where only one account has a value, that value is kept, whatever
# was passed. Where both have one and the two differ, the caller has to say
# which survives, and nothing is touched until every such choice is made:
#   name                          :into | :from | a new handle
#   email, phone, eth, sol,       :into | :from
#   telegram, wechat
# `wechat` is one choice for all four WeChat columns (openid, unionid, mini and
# web openid) and the mini-program identities: they are one WeChat identity
# and are kept or dropped together (a mini-program identity of the other side
# for an app the kept side has no identity for still comes across).
# Surf/soda sign-ins (soda_identities) all come across: an account may hold
# any number of them.
# A new handle is the one choice that applies even when only one account has
# a name; it has to meet the handle rule like any name being chosen. A handle
# taken over from either account is kept as it is, even one that predates
# the rule. The values not kept are gone — they are cleared from `from` too,
# and no other account may hold them. An unknown choice key raises, as does
# merging into a deactivated account.
#
# Profile: `into` wins; whatever it lacks (nickname, avatar, bio, ref_id, a
# social link, a `data` key) is filled in from `from`.
#
# Deliberately not carried over:
#   - OAuth consents and tokens: they stay on `from` and stop working with
#     it, because a merge must not hand a third party access to the surviving
#     account.
#   - Platform admin (`admin`, `permissions`): `into` keeps its own. Merging
#     must never be a way to gain privileges.
#   - Federation keys (`fed_*` on users): `into` keeps its own actor; remote
#     servers following `from`'s actor will see it go away.
#
# A table this code knows about but the database does not have yet (a feature
# whose migration has not reached that database) is skipped: with no table
# there is nothing of `from`'s in it to move. Skipped tables are logged.
class UserMerger
  # Choices callers make with :into / :from, and the columns each one moves.
  IDENTITIES = {
    email: %i[email],
    phone: %i[phone],
    eth: %i[eth],
    sol: %i[sol],
    telegram: %i[telegram_id],
    wechat: %i[wechat_openid wechat_unionid wechat_mini_openid wechat_web_openid]
  }.freeze
  IDENTITY_COLUMNS = IDENTITIES.values.flatten.freeze
  CHOICES = [ :name, *IDENTITIES.keys ].freeze

  # Filled in from `from` when `into` has none.
  PROFILE_COLUMNS = %i[nickname image_url bio ref_id].freeze

  # Participant statuses, best first: when both accounts registered for one
  # event, the better registration is the one kept.
  PARTICIPANT_RANK = %w[attending pending waitlisted maybe declined cancelled].freeze

  class ChoiceRequired < ArgumentError; end

  def self.call(from:, into:, **choices)
    new(from, into, **choices).call
  end

  def initialize(from, into, **choices)
    @from = from
    @into = into
    @choices = choices
  end

  def call
    raise ArgumentError, "cannot merge a user into itself" if @from.id == @into.id
    # The survivor has to be an account someone can sign in to: merging into
    # a deactivated one (most likely the two arguments swapped, with `into`
    # an account already merged away) would leave both accounts dead.
    raise ArgumentError, "cannot merge into a deactivated account" if @into.deprecated?

    unknown = @choices.keys - CHOICES
    raise ArgumentError, "unknown choice #{unknown.join(', ')}; expected #{CHOICES.join(', ')}" if unknown.any?

    @missing = []
    identities = resolve_identities
    name = resolve_name
    raise_missing(@missing)

    User.transaction do
      @from.lock!
      @into.lock!
      move_data
      move_identity_and_profile(identities, name)
      @from.update_columns(active: false, updated_at: Time.current)
    end

    @into.reload
  end

  private

  # --- choices ---------------------------------------------------------------

  # => { email: :into | :from | nil, ... } (nil: neither account has one).
  # A missing choice is noted in @missing; an invalid one raises at once.
  def resolve_identities
    IDENTITIES.to_h do |key, columns|
      values = lambda do |user|
        mini = key == :wechat ? user.wechat_miniprogram_identities.order(:appid).pluck(:openid) : []
        columns.map { |c| user[c].presence } + mini
      end
      [ key, pick(key, values.(@from), values.(@into)) ]
    end
  end

  # => the surviving handle, or nil when neither account has one. Sets
  # @new_handle when it is a new one rather than either account's own.
  def resolve_name
    choice = @choices[:name]
    if choice.is_a?(String) && !%w[into from].include?(choice)
      raise ArgumentError, "name: a new handle cannot be blank" if choice.blank?

      @new_handle = true
      return choice
    end

    pick(:name, [ @from.name.presence ], [ @into.name.presence ]) == :from ? @from.name : @into.name
  end

  # Which account's value survives: whichever has one when only one does, the
  # caller's choice when both do and they differ.
  def pick(key, from_values, into_values)
    choice = @choices[key]&.to_s&.to_sym
    if choice && !%i[into from].include?(choice)
      raise ArgumentError, "#{key}: choose :into or :from, not #{choice.inspect}"
    end

    from_has = from_values.any?
    into_has = into_values.any?
    if from_has && into_has && from_values != into_values then choice || (@missing << key && nil)
    elsif into_has then :into
    elsif from_has then :from
    end
  end

  def raise_missing(keys)
    return if keys.empty?

    shown = keys.map do |key|
      columns = key == :name ? %i[name] : IDENTITIES.fetch(key)
      values = ->(user) { columns.map { |c| user[c] }.compact.join("/") }
      "#{key} (into: #{values.(@into)}, from: #{values.(@from)})"
    end
    raise ChoiceRequired, "both accounts have #{shown.join(', ')}; choose which to keep"
  end

  # --- identity and profile --------------------------------------------------

  # `from`'s unique values are cleared first so `into` can take them in the
  # same transaction; its handle registry rows go with its name.
  def move_identity_and_profile(identities, name)
    taken = @from.attributes.symbolize_keys.slice(*IDENTITY_COLUMNS, :name)
    @from.update_columns(IDENTITY_COLUMNS.index_with(nil).merge(name: nil))
    Domain.where(item_type: "User", item_id: @from.id).delete_all
    move_identity_rows(identities[:wechat])

    identities.each do |key, pick|
      next unless pick == :from
      IDENTITIES.fetch(key).each { |column| @into[column] = taken[column] }
    end
    if name != @into.name
      # A new handle is being chosen and meets the handle rule; one of the two
      # accounts' own is taken over as it is (HandleName#adopt_handle).
      @new_handle ? @into.name = name : @into.adopt_handle(name)
    end

    PROFILE_COLUMNS.each { |c| @into[c] = @from[c] if @into[c].blank? && @from[c].present? }
    @into.social_links = fill(@into.social_links, @from.social_links)
    @into.data = fill(@into.data, @from.data)
    @into.last_signin_at = [ @into.last_signin_at, @from.last_signin_at ].compact.max
    @into.save!
  end

  # Identity rows on this line. Mini-program identities are one per app per
  # account: where both have one for an app, the WeChat choice decides.
  def move_identity_rows(wechat_pick)
    loser, winner = wechat_pick == :from ? [ @into, @from ] : [ @from, @into ]
    if table?("wechat_miniprogram_identities")
      sql("DELETE FROM wechat_miniprogram_identities l WHERE l.user_id = #{q(loser.id)} AND EXISTS " \
        "(SELECT 1 FROM wechat_miniprogram_identities w WHERE w.user_id = #{q(winner.id)} AND w.appid = l.appid)")
    end
    move("wechat_miniprogram_identities", "user_id")
    move("soda_identities", "user_id")
  end

  # `mine` with its blank keys filled from `theirs`.
  def fill(mine, theirs)
    mine = mine.to_h
    theirs.to_h.each { |k, v| mine[k] = v if mine[k].blank? && v.present? }
    mine
  end

  # --- data ------------------------------------------------------------------

  def move_data
    # BEFORE the membership dedup, and that order is load-bearing:
    # Membership#after_destroy drops the leaver's team memberships in that
    # group, so deduping memberships first would delete `from`'s team rows
    # while they were still waiting to be handed over — the merge would
    # succeed and the teams would silently vanish.
    dedupe_and_repoint(:team_memberships, :team_id)

    merge_memberships
    merge_participants
    dedupe_and_repoint(:track_roles, :track_id)
    dedupe_and_repoint(:form_submissions, :form_id)
    dedupe_and_repoint(:social_profiles, :group_id)
    merge_conversations
    merge_event_roles
    merge_social_graph

    # Content and money: plain repoints, nothing unique per user.
    {
      "markers" => %w[owner_id], "venues" => %w[owner_id],
      "stripe_settings" => %w[user_id],
      "wechat_pay_settings" => %w[user_id], "withdrawals" => %w[user_id processed_by_id],
      "badge_classes" => %w[creator_id], "badges" => %w[owner_id creator_id],
      "comments" => %w[user_id], "vouchers" => %w[sender_id receiver_id],
      "activities" => %w[initiator_id receiver_id],
      "ticket_items" => %w[user_id], "refunds" => %w[requested_by_user_id],
      "coupon_redemptions" => %w[user_id], "after_sale_requests" => %w[user_id],
      "shipping_addresses" => %w[user_id], "shipments" => %w[operator_user_id],
      "shops" => %w[opened_by_user_id], "reviews" => %w[decided_by_id],
      "group_invites" => %w[receiver_id sender_id], "forms" => %w[created_by_id],
      # Discussion and its moderation trail: the person who posted, hid or
      # deleted something still exists, as `into`.
      "topics" => %w[user_id last_reply_user_id flagged_by_id deleted_by_id],
      "replies" => %w[user_id flagged_by_id deleted_by_id],
      "polls" => %w[user_id flagged_by_id deleted_by_id],
      "social_profiles" => %w[hidden_by_id],
      "hackathons" => %w[user_id flagged_by_id deleted_by_id],
      "hackathon_projects" => %w[user_id flagged_by_id],
      "community_projects" => %w[user_id], "community_project_comments" => %w[user_id],
      "reports" => %w[user_id resolved_by_id],
      # A developer's OAuth clients follow the developer (consents do not).
      "oauth_applications" => %w[owner_id],
      "ticketing_activities" => %w[actor_user_id],
      # This line's review and moderation trail.
      "refund_requests" => %w[user_id reviewed_by_id], "campaigns" => %w[owner_id reviewed_by_id],
      "campaign_review_logs" => %w[reviewer_id], "group_review_logs" => %w[reviewer_id],
      "groups" => %w[reviewed_by_id], "participants" => %w[reviewed_by_id],
      "events" => %w[owner_id moderated_by_id],
      "content_reports" => %w[reviewer_id restored_by_id]
    }.each { |table, columns| columns.each { |column| move(table, column) } }

    # Orders: an idempotency key is unique per buyer; a clash means the same
    # client request was replayed on both accounts, so `from`'s copy drops it.
    if table?("orders")
      sql("UPDATE orders f SET idempotency_key = NULL WHERE f.user_id = #{q(@from.id)} AND f.idempotency_key IS NOT NULL " \
          "AND EXISTS (SELECT 1 FROM orders i WHERE i.user_id = #{q(@into.id)} AND i.idempotency_key = f.idempotency_key)")
    end
    move("orders", "user_id")

    # One per person per thing: `from`'s row goes where `into` already has one.
    move("poll_votes", "user_id", unique_with: %w[poll_id option_id])
    move("hackathon_project_stars", "user_id", unique_with: %w[project_id], model: HackathonProjectStar)
    # One project per hackathon per person: a second one in the same
    # hackathon cannot come across.
    move("hackathon_project_members", "user_id", unique_with: %w[hackathon_id], model: HackathonProjectMember)
    move("community_project_members", "user_id", unique_with: %w[community_project_id])
    move("ticket_waitlist_entries", "user_id", unique_with: %w[event_id],
         clash: "f.status IN ('waiting','offered') AND i.status IN ('waiting','offered')")
    move("fed_participations", "user_id", unique_with: %w[fed_event_id])
    move_polymorphic("fed_follows", "local_type", "local_id", unique_with: %w[fed_actor_id direction])
    move_polymorphic("fed_deliveries", "sender_type", "sender_id")
    move_polymorphic("reports", "target_type", "target_id")
    move("event_team_check_ins", "user_id", unique_with: %w[event_id])
    move("creation_receipts", "user_id", unique_with: %w[request_key])
    move("content_reports", "reporter_id", unique_with: %w[target_type target_id],
         clash: "f.status = 'pending' AND i.status = 'pending'")
    move_polymorphic("content_reports", "target_type", "target_id")
  end

  # Both in the same group: keep the higher-ranked role, not an arbitrary one.
  def merge_memberships
    @from.memberships.find_each do |m|
      existing = Membership.find_by(user_id: @into.id, group_id: m.group_id)
      if existing
        if Membership::ROLE_RANK.fetch(m.role, -1) > Membership::ROLE_RANK.fetch(existing.role, -1)
          existing.update!(role: m.role)
        end
        m.destroy!
      else
        m.update!(user_id: @into.id)
      end
    end
  end

  # Both registered for one event: keep the better registration (a check-in,
  # then status), hand it the other's orders, and keep the seat count right.
  def merge_participants
    Participant.where(user_id: @from.id).find_each do |theirs|
      mine = Participant.find_by(user_id: @into.id, event_id: theirs.event_id)
      unless mine
        theirs.update_columns(user_id: @into.id)
        next
      end

      keep, drop = [ mine, theirs ].sort_by do |p|
        [ p.checked_in_at ? 0 : 1, PARTICIPANT_RANK.index(p.status) || PARTICIPANT_RANK.size ]
      end
      TicketItem.where(participant_id: drop.id).update_all(participant_id: keep.id)
      drop.delete
      keep.update_columns(user_id: @into.id) if keep == theirs
      if keep.seated? && drop.seated?
        Event.where(id: keep.event_id).where("participant_count > 0")
             .update_all("participant_count = participant_count - 1")
      end
      keep.refresh_payment_status!
    end
  end

  # event_roles.item is polymorphic (User | Group), unique per event and item.
  def merge_event_roles
    EventRole.where(item_type: "User", item_id: @from.id).find_each do |r|
      if EventRole.exists?(item_type: "User", item_id: @into.id, event_id: r.event_id)
        r.destroy!
      else
        r.update!(item_id: @into.id)
      end
    end
  end

  # Follows and blocks, both ways. What the two accounts said about each
  # other means nothing once they are one person, so those rows go.
  def merge_social_graph
    pair = [ @from.id, @into.id ]
    Follow.where(user_id: pair, target_type: "User", target_id: pair).delete_all
    Block.where(user_id: pair, target_user_id: pair).delete_all

    move("follows", "user_id", unique_with: %w[target_type target_id])
    sql("DELETE FROM follows f WHERE f.target_type = 'User' AND f.target_id = #{q(@from.id)} " \
        "AND EXISTS (SELECT 1 FROM follows i WHERE i.target_type = 'User' AND i.target_id = #{q(@into.id)} AND i.user_id = f.user_id)")
    sql("UPDATE follows SET target_id = #{q(@into.id)} WHERE target_type = 'User' AND target_id = #{q(@from.id)}")

    move("blocks", "user_id", unique_with: %w[target_user_id])
    move("blocks", "target_user_id", unique_with: %w[user_id])
  end

  # Direct messages. Each conversation is keyed by its (sorted) pair of
  # people, so `from`'s conversations are re-keyed to `into`; where `into`
  # already talks to the same person, the two threads become one. A thread
  # between `from` and `into` themselves has no other side and goes.
  def merge_conversations
    ConversationMember.where(user_id: @from.id).includes(:conversation).find_each do |member|
      conversation = member.conversation
      other_id = conversation.other_user_id(@from)

      if other_id == @into.id
        conversation.destroy!
        next
      end

      low, high = Conversation.pair_ids(@into.id, other_id)
      existing = Conversation.find_by(user_low_id: low, user_high_id: high)
      if existing
        conversation.messages.update_all(conversation_id: existing.id)
        latest = [ existing.last_message_at, conversation.last_message_at ].compact.max
        existing.update_columns(last_message_at: latest, updated_at: Time.current)
        conversation.members.delete_all
        conversation.delete
      else
        conversation.update_columns(user_low_id: low, user_high_id: high)
        member.update_columns(user_id: @into.id)
      end
    end
    Message.where(sender_id: @from.id).update_all(sender_id: @into.id)
    Conversation.where(created_by_id: @from.id).update_all(created_by_id: @into.id)
  end

  # For model tables unique on (user_id, scope_column), with callbacks that
  # must run: a row `into` already has is destroyed rather than repointed.
  def dedupe_and_repoint(table, scope_column)
    klass = table.to_s.classify.constantize
    klass.where(user_id: @from.id).find_each do |row|
      if klass.exists?(user_id: @into.id, scope_column => row[scope_column])
        row.destroy!
      else
        row.update!(user_id: @into.id)
      end
    end
  end

  # Repoints table.column from `from` to `into`. With `unique_with`, rows of
  # `from` that would collide with one of `into`'s (same values there, and
  # `clash` if given) are removed first — through `model` when its callbacks
  # must run, else directly.
  def move(table, column, unique_with: nil, clash: nil, model: nil)
    return unless table?(table)

    if unique_with
      same = unique_with.map { |c| "i.#{c} = f.#{c}" }
      same << clash if clash
      dupes = "SELECT f.id FROM #{table} f WHERE f.#{column} = #{q(@from.id)} AND EXISTS " \
              "(SELECT 1 FROM #{table} i WHERE i.#{column} = #{q(@into.id)} AND #{same.join(' AND ')})"
      if model
        model.where(id: conn.select_values(dupes)).destroy_all
      else
        sql("DELETE FROM #{table} WHERE id IN (#{dupes})")
      end
    end
    sql("UPDATE #{table} SET #{column} = #{q(@into.id)} WHERE #{column} = #{q(@from.id)}")
  end

  def move_polymorphic(table, type_column, id_column, unique_with: nil)
    return unless table?(table)

    if unique_with
      same = unique_with.map { |c| "i.#{c} = f.#{c}" }.join(" AND ")
      sql("DELETE FROM #{table} f WHERE f.#{type_column} = 'User' AND f.#{id_column} = #{q(@from.id)} AND EXISTS " \
          "(SELECT 1 FROM #{table} i WHERE i.#{type_column} = 'User' AND i.#{id_column} = #{q(@into.id)} AND #{same})")
    end
    sql("UPDATE #{table} SET #{id_column} = #{q(@into.id)} WHERE #{type_column} = 'User' AND #{id_column} = #{q(@from.id)}")
  end

  # Whether the database has this table; a missing one is logged once.
  def table?(name)
    @tables ||= conn.tables.to_set
    return true if @tables.include?(name)

    @skipped_tables ||= Set.new
    Rails.logger.info("[user_merger] #{name} does not exist here; nothing to move") if @skipped_tables.add?(name)
    false
  end

  def conn = User.connection
  def q(value) = conn.quote(value)
  def sql(statement) = conn.execute(statement)
end

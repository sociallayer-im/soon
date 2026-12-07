class User < ApplicationRecord
  scope :publicly_discoverable, -> { where(active: true).where("COALESCE(users.data->>'visibility', 'public') = 'public'") }
  # Private notifications cannot retain foreign keys to a removed identity.
  # Merging repoints both associations first; explicit account deletion removes them.
  has_many :received_activities, class_name: "Activity", foreign_key: :receiver_id, dependent: :delete_all
  has_many :initiated_activities, class_name: "Activity", foreign_key: :initiator_id, dependent: :delete_all
  has_many :campaigns, foreign_key: :owner_id, dependent: :destroy
  has_many :memberships, dependent: :delete_all
  has_many :follows, dependent: :destroy
  has_many :incoming_follows, class_name: "Follow", as: :target, dependent: :destroy
  has_many :social_profiles, dependent: :delete_all
  has_many :stripe_settings, dependent: :destroy
  has_many :withdrawals, dependent: :destroy
  has_many :groups, through: :memberships
  has_many :events, foreign_key: "owner_id", dependent: :destroy
  has_many :participants, dependent: :destroy
  has_many :participated_events, through: :participants, source: :event
  has_many :markers, foreign_key: "owner_id", dependent: :destroy
  has_many :venues, foreign_key: "owner_id", dependent: :destroy
  has_many :track_roles, dependent: :destroy
  has_many :topics, dependent: :destroy
  has_many :replies, dependent: :destroy
  has_many :team_memberships, dependent: :destroy
  has_many :teams, through: :team_memberships
  has_many :tracks, through: :track_roles
  has_many :domains, as: :item, dependent: :destroy
  has_many :created_badge_classes, class_name: "BadgeClass", foreign_key: "creator_id", dependent: :destroy
  has_many :owned_badges, class_name: "Badge", foreign_key: "owner_id", dependent: :destroy
  has_many :created_badges, class_name: "Badge", foreign_key: "creator_id", dependent: :destroy

  # OAuth. Every one of these carries a live FK to users, so without
  # `dependent:` deleting a user who has ever authorized an app dies with
  # ActiveRecord::InvalidForeignKey.
  #
  # A merge leaves consents and credentials on the absorbed account, where
  # they stop working with it, rather than repointing them: a merge must not
  # hand a third party access to the surviving account. The applications the
  # user *owns* are repointed instead (UserMerger), since a developer's clients
  # should follow the developer.
  has_many :wechat_miniprogram_identities, inverse_of: :user, dependent: :destroy
  has_many :soda_identities, inverse_of: :user, dependent: :delete_all
  has_many :oauth_applications, foreign_key: "owner_id", dependent: :destroy
  has_many :oauth_grants, dependent: :destroy
  has_many :oauth_access_tokens, dependent: :destroy
  has_many :oauth_refresh_tokens, dependent: :destroy
  has_many :oauth_authorization_codes, dependent: :destroy
  has_many :blocks, dependent: :delete_all
  # Direct messages: the person leaves their conversations; what they sent
  # stays for the other side (messages.sender_id is nulled by the database).
  has_many :conversation_members, dependent: :delete_all
  has_many :reports, dependent: :delete_all

  normalizes :email, with: ->(e) { e.strip.downcase }
  normalizes :eth,   with: ->(a) { a.strip.downcase }

  # A user signs in via at least one identity: email (code login / Google),
  # phone (CN SMS code), eth (SIWE wallet), sol (Solana wallet), or WeChat
  # (CN 服务号 网页授权). Wallet-, phone- and WeChat-first accounts have no email
  # until they bind one, and no name until they register one.
  #
  # `phone` is always canonical E.164 (+8613800138000). AuthController owns the
  # normalisation — nothing else writes this column, and the uniqueness here
  # only holds because of that: two spellings of one number would be two rows.
  validates :email, uniqueness: true, allow_nil: true
  validates :phone, uniqueness: true, allow_nil: true
  validates :eth,   uniqueness: true, allow_nil: true
  validates :sol,   uniqueness: true, allow_nil: true
  validates :dm_policy, inclusion: { in: %w[everyone community following nobody] }
  validates :wechat_openid,  uniqueness: true, allow_nil: true
  validates :wechat_unionid, uniqueness: true, allow_nil: true
  validates :wechat_web_openid, uniqueness: true, allow_nil: true
  validates :wechat_mini_openid, uniqueness: true, allow_nil: true
  validate  :has_login_identity

  # `name` is the user's unique identifier/username (the handle concept). It must
  # be a well-formed slug and unique (the column is uniquely indexed). It is nil
  # until the user picks one on the register screen.
  #
  # The shape of it lives in HandleName, shared with Group — the two used to
  # disagree with each other and with the frontend. See that file.
  validates :name, uniqueness: true, allow_nil: true
  include HandleName

  # Platform administrators curate cross-group content: homepage featured/top
  # tags, popup-city removal. Two markers answer to this — the `admin` boolean
  # (the current one) and "admin" in the legacy `permissions` array — because
  # the array predates the column and still carries the live admins.
  #
  # `admin` is absent from UsersController's profile permit list on purpose.
  # The only requests that change it are POST and DELETE /platform_admins,
  # and only a current platform admin can call those.
  def platform_admin?
    admin? || permissions.include?("admin")
  end

  # Where platform-wide notices go (a new group registering, today). Deliberately
  # keyed on the `admin` column alone: `permissions` is an authorization legacy
  # and being able to remove a popup city is not the same as wanting mail about
  # every group that signs up. Blank addresses are dropped here rather than at
  # each call site — a wallet- or WeChat-first admin has no email to write to.
  # A deactivated admin keeps the flag (#deprecate! only clears profile) but
  # is not written to.
  def self.admin_emails
    where(admin: true, active: true).where.not(email: [ nil, "" ]).distinct.pluck(:email)
  end

  private def has_login_identity
    return if [ email, phone, eth, sol, wechat_openid, wechat_unionid, wechat_mini_openid, wechat_web_openid ].any?(&:present?) || soda_identities.any? || wechat_miniprogram_identities.any?

    errors.add(:base, "must have an email, eth, sol, or wechat identity")
  end

  # Profile keys in `data` that #deprecate! clears: what a profile page shows
  # about the person. Settings (locale, visibility, notification preferences)
  # stay.
  DEPRECATED_DATA_KEYS = %w[cover_image_url city introduction interests frequent_space_ids
                            public_links contact].freeze

  # `active: false` is a deactivated account: it can no longer sign in (every
  # sign-in path ends in AuthController#render_token, which refuses it), any
  # token it already holds stops working (BaseController#user_from_payload,
  # OAuth access and refresh tokens), and it is left out of search and user
  # lists. Set by #deprecate!, and on the absorbed account by #merge_account.
  def deprecated? = !active?

  # Soft account deletion. The account row stays, and so does everything it
  # took part in (events, registrations, orders, posts — no other table's rows
  # change), but:
  #   - its public face is wiped: handle and nickname, avatar and cover, bio,
  #     social links and profile fields, wallet addresses. The handle is freed
  #     for anyone to take; links to the profile fall back to its id.
  #   - it can never sign in again. Its email, phone and WeChat ids stay on the
  #     row, so signing in with them is refused rather than creating a fresh
  #     account (wallets are cleared, so a wallet sign-in would start a new one).
  #   - every group it owns is frozen (as GroupsController#freeze does).
  # Internal only (console/runner); not reversible by any API.
  def deprecate!
    transaction do
      lock!
      Group.where(id: memberships.where(role: "owner").select(:group_id), active: true)
           .find_each { |group| group.update!(active: false) }
      Domain.where(item_type: "User", item_id: id).delete_all

      self.active = false
      self.name = nil
      self.nickname = nil
      self.image_url = nil
      self.bio = nil
      self.social_links = {}
      self.eth = nil
      self.sol = nil
      self.data = data.to_h.except(*DEPRECATED_DATA_KEYS)
      # A wallet-only account has no sign-in identity left, which the
      # validation otherwise insists on; this one is never signing in again.
      save!(validate: false)
    end
    self
  end

  # Folds `other` into this account; `other` stays as a deactivated record
  # that can no longer sign in (see #deprecated?). Internal only (no
  # API): run from a console or runner. Events, registrations, tickets and
  # orders, memberships (and so groups), badges, posts, messages and the rest
  # all move here; see UserMerger for exactly what moves and what does not.
  #
  # Where both accounts have a value only one may keep and the two differ,
  # say which with :self (this account's) or :other. That choice is required:
  # nothing changes until every one is made, and a missing one raises
  # UserMerger::ChoiceRequired naming both values:
  #
  #   keeper.merge_account(dupe, name: :other, email: :self, phone: :other)
  #   keeper.merge_account(dupe, name: "new-handle", wechat: :other)
  #
  #   name:                          :self | :other | a new handle
  #   email:, phone:, eth:, sol:,    :self | :other
  #   telegram:, wechat:             (wechat = all four WeChat ids together)
  #
  # Where only one account has a value it is kept, whatever was passed. An
  # unknown choice raises, and so does merging into a deactivated account.
  # Profile fields this account lacks (nickname, avatar, bio, social links,
  # profile data) are filled in from `other`.
  def merge_account(other, **choices)
    sides = { "self" => :into, "other" => :from }
    mapped = choices.to_h do |key, value|
      side = sides[value.to_s] if value.is_a?(Symbol) || (value.is_a?(String) && key != :name)
      next [ key, side ] if side
      next [ key, value ] if key == :name && value.is_a?(String)

      raise ArgumentError, "#{key}: choose :self or :other#{' or give a new handle' if key == :name}"
    end
    UserMerger.call(from: other, into: self, **mapped)
  end

  # Looks a user up by primary key OR unique username — API paths accept either
  # (/users/0GA2... or /users/alice). Raises RecordNotFound like find.
  def self.resolve!(identifier)
    find_by(id: identifier) || find_by!(name: identifier)
  end
end

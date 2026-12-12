class EventBlueprint < Blueprinter::Base
  identifier :id

  # Default view stays light — it's used for LISTS (index, pending_approval)
  # and echoed back on create/update. `content` is excluded: some events carry
  # markdown with embedded base64 images running into multiple MB, and no list
  # or card UI renders it — the detail page always re-fetches via :extended.
  fields :title, :start_time, :end_time, :timezone, :status, :visibility,
         :meeting_url, :external_url, :category, :kind, :tags, :pinned,
         :max_participant, :participant_count, :require_approval, :requirement_tags,
         :image_url, :recurring_id, :form_id, :created_at

  # Why a pending event is held ("group", "venue"): what the submitter is
  # waiting on, and what the reviewer is being asked about.
  field :review_reasons, if: ->(_n, event, _o) { event.status == "pending" } do |event|
    EventReview.reasons(event)
  end

  field :city do |event|
    event[:city] if event.has_attribute?(:city)
  end

  # ticket_price is the cheapest normal-ticket WeChat fiat price, in fen.
  # Null means that price does not exist. has_non_wechat_price is true when
  # any payment method is left out of that minimum.
  field :has_tickets, if: ->(_n, _o, options) { options.key?(:attending_ids) } do |event|
    event.tickets.any?
  end
  field :ticket_price do |event|
    event.listed_ticket_price
  end
  field :ticket_currency do |event|
    event.listed_ticket_price.nil? ? nil : "cny"
  end
  field :has_non_wechat_price do |event|
    event.listed_non_wechat_price?
  end

  # Viewer flags — only emitted when the request was authenticated and the
  # controller passed the viewer's sets (see Api::BaseController#personalization_options).
  field :is_attending, if: ->(_n, _o, options) { options.key?(:attending_ids) } do |event, options|
    options[:attending_ids].include?(event.id)
  end
  field :is_event_team, if: ->(_n, _o, options) { options.key?(:event_team_ids) } do |event, options|
    options[:event_team_ids].include?(event.id)
  end
  field :is_starred, if: ->(_n, _o, options) { options.key?(:starred_ids) } do |event, options|
    options[:starred_ids].include?(event.id)
  end
  field :is_owner, if: ->(_n, _o, options) { options.key?(:viewer_id) } do |event, options|
    event.owner_id == options[:viewer_id]
  end

  # How many visible events the series of a search result has; search shows
  # a recurring series once (SiteSearch).
  field :recurring_count, if: ->(_n, _o, options) { options.key?(:recurring_counts) } do |event, options|
    options[:recurring_counts][event.id]
  end

  association :group, blueprint: GroupBlueprint
  association :place, blueprint: PlaceBlueprint
  association :venue, blueprint: VenueRefBlueprint
  # In the default view: the miniprogram's event cards show hosts in lists.
  association :event_roles, blueprint: EventRoleBlueprint
  # The place to show and open in a map: the event's own, else its venue's.
  field(:map_place) { |event| event.map_place&.map_ref }
  association :owner, blueprint: UserBlueprint
  association :track, blueprint: TrackRefBlueprint

  field :is_moderated do |event|
    event.moderated_at.present?
  end

  view :extended do
    field :can_manage_orders do |_event, options|
      !!options[:can_manage_orders]
    end
    field :can_edit do |_event, options|
      !!options[:can_edit]
    end
    field :can_manage_participants do |_event, options|
      !!options[:manage_participants]
    end
    field :can_check_in do |_event, options|
      !!options[:manage_participants]
    end
    field :can_register do |event, options|
      options.fetch(:can_register) { event.registration_open? }
    end
    field :registration_unavailable_reason do |_event, options|
      options[:registration_unavailable_reason]
    end
    field :waitlist_enabled do |event|
      event.waitlist_enabled?
    end
    field :registration_full do |event|
      event.participant_capacity_error.present?
    end

    field(:ticket_waitlist, if: ->(_n, _o, options) { options.key?(:ticket_waitlist) }) { |_event, options| options[:ticket_waitlist] }

    field :content
    # Confirmed-attendees-only image (group QR code). The controller decides
    # who qualifies (EventsController#reveal_image_note?); absent from the
    # payload entirely for everyone else, so a signed-out fetch can't leak it.
    field :image_note, if: ->(_n, _o, options) { options[:reveal_image_note] }
    # notes is the text half of the same "shown after you're in" section
    # (EventForm labels it that way), so it follows the same rule. It used to be
    # in the default view, which put it in every public list/search response.
    field :notes, if: ->(_n, _o, options) { options[:reveal_image_note] }
    # Withdrawn (soft-deleted) participants are not attendees — reject in Ruby
    # so a preloaded association isn't re-queried. Confirmed attendees only, for
    # managers too: the review queues have their own filtered list endpoints.
    #
    # This array is the part of the response that grows without bound — one
    # embedded user per RSVP — and the detail page shows it behind a tab most
    # visitors never open. `include_participants: false` leaves it out; the
    # list then comes from GET /events/:id/participants when it's actually
    # wanted. Opt-out rather than opt-in so already-deployed clients, which
    # index into this array, keep working.
    association :participants, blueprint: ParticipantBlueprint,
                if: ->(_n, _o, options) { options[:include_participants] != false } do |event, options|
      event.participants.select(&:confirmed_public?)
    end
    # The viewer's own RSVP. Without it, dropping the array above would also
    # drop the answer to "have I joined, did my payment go through, was I
    # checked in" — which is what the page's primary button is made of.
    association :current_participant, blueprint: ParticipantBlueprint,
                if: ->(_n, _o, options) { options.key?(:current_participant) } do |_event, options|
      options[:current_participant]
    end
    field :can_edit, if: ->(_n, _o, options) { options.key?(:can_edit) } do |_event, options|
      options[:can_edit]
    end
    field :can_manage_tickets, if: ->(_n, _o, options) { options.key?(:can_manage_tickets) } do |_event, options|
      options[:can_manage_tickets]
    end
    field :can_view_submissions, if: ->(_n, _o, options) { options.key?(:can_view_submissions) } do |_event, options|
      options[:can_view_submissions]
    end
    field(:activity_history_categories) { |_event, options| options[:activity_history_categories] }
    field(:group_pass_required) { |_event, options| options[:group_pass_required] }
    field(:group_pass_allows_join) { |_event, options| options[:group_pass_allows_join] }
    association :current_group_passes, blueprint: TicketBlueprint,
                if: ->(_n, _o, options) { options.key?(:current_group_passes) } do |_event, options|
      options[:current_group_passes]
    end
    association :tickets, blueprint: TicketBlueprint, view: :extended
  end
end

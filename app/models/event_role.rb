class EventRole < ApplicationRecord
  surf_visible_by(:event_id) { Event.select(:id) }
  default_scope { where.not(item_type: "Group").or(where(item_type: nil)).or(where(item_id: SurfGroupVisibility.group_ids)) if SurfGroupVisibility.group_ids }

  # The four values production actually holds (13k rows migrated from sails):
  # group_host  — the Group presented as host
  # custom_host — a hand-typed host (often no account)
  # co_host / speaker — people, either linked accounts or email invites
  # judge       — a hackathon's jury, listed on its registration event
  #               (design/HACKATHON_MODULE.md §2.1). A listing only: it is
  #               NOT in EventPolicy::EDITOR_ROLES, so a judge cannot edit
  #               the event the way every other role holder can.
  ROLES = %w(group_host custom_host co_host speaker judge).freeze

  def self.linked_to(user)
    return none unless user
    scope = where(item_type: "User")
    identities = scope.where(item_id: user.id)
    identities = identities.or(scope.where(email: user.email)) if user.email.present?
    identities
  end

  belongs_to :event
  # item is optional: email-invited co-hosts and hand-typed speakers have no
  # account — they carry only email/display_name/image_url (1.6k prod rows).
  belongs_to :item, polymorphic: true, optional: true

  validates :item_type, presence: true, inclusion: { in: %w(User Group) }
  validates :role, presence: true, inclusion: { in: ROLES }
  # optional: true also stops Rails checking that a *present* item_id resolves,
  # so re-assert it: a role that names an item must name a real one.
  validates :item, presence: true, if: -> { item_id.present? }
  # allow_nil: several account-less roles per event are legitimate, and the
  # backing unique index treats NULLs as distinct anyway.
  validates :item_id, uniqueness: { scope: [:event_id, :item_type], allow_nil: true,
                                    message: "can only have one role per item per event" }

  EMAIL = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/

  before_validation :link_account_by_email

  private

  # A person added by email is the account with that email, when there is one.
  # The organizer can't find it themselves — search never matches emails, so
  # nobody can look up whose an address is — which is how a co-host typed as
  # "someone@example.com" ended up a bare name with no account and no rights.
  # An email typed where the name goes is moved to `email`, so it isn't shown
  # as the person's name either way.
  def link_account_by_email
    return unless item_type == "User" && item_id.blank?

    name = display_name.to_s.strip
    if email.blank? && name.match?(EMAIL)
      self.email = name
      self.display_name = nil
    end
    address = email.to_s.strip.downcase
    return if address.blank?

    user = User.where(active: true).find_by("lower(email) = ?", address)
    # One role per account per event: someone already on the event keeps
    # that role, and this one stays an email entry.
    if user && !(event && event.event_roles.where(item_type: "User", item_id: user.id).where.not(id: id).exists?)
      self.item_id = user.id
      self.display_name = user.nickname.presence || user.name if display_name.blank? || display_name.strip.casecmp?(address)
      self.image_url ||= user.image_url
    elsif display_name.blank?
      self.display_name = address.split("@").first
    end
  end
end

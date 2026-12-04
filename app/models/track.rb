class Track < ApplicationRecord
  surf_visible_by

  belongs_to :group
  has_many :events, dependent: :nullify
  has_many :track_roles, dependent: :destroy
  has_many :users, through: :track_roles

  # Old private flags predate pass authorization. New tracks and tracks
  # explicitly switched from public to private opt in to the pass gate.
  scope :private_tracks, -> { where(is_private: true, group_pass_access_required: true) }

  before_validation :enable_pass_access, if: -> { is_private? && will_save_change_to_is_private? }

  def requires_private_pass? = is_private? && group_pass_access_required?

  private def enable_pass_access
    self.group_pass_access_required = true
  end

  def self.visible_to(user)
    public_tracks = where.not(id: Track.private_tracks.select(:id))
    return public_tracks unless user
    return all if user.platform_admin?

    managed = user.memberships.where(role: %w[manager owner]).select(:group_id)
    grants = TicketItem.active_group_passes(user.id, Track.select(:group_id))
                       .with_private_track_grants.except(:includes)
                       .pluck(:private_track_ids).flatten.uniq
    public_tracks.or(where(group_id: managed)).or(where(id: grants))
  end

  validates :name, presence: true, uniqueness: true
end

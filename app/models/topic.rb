# A discussion thread inside one category.
#
# Four states, each its own nullable timestamp rather than values in a status
# column, so each fact lives in one place and records when it happened:
#
#   pinned_at  — pinned within its category
#   closed_at  — locked, takes no more replies (still readable)
#   flagged_at — hidden from everyone except its author and managers
#   deleted_at — soft deleted, hidden from everyone including its author
#
# See design/DISCUSSION_PLAN.md 1.3.
class Topic < ApplicationRecord
  surf_visible_by

  include SiteNotifiable
  after_save :refresh_discovery_signal, if: -> { (saved_changes.keys & %w[id deleted_at flagged_at category_id group_id event_id sync_to_community]).any? }
  def refresh_discovery_signal
    ([group_id] + Array(saved_changes["group_id"]).compact).uniq.each { |id| DiscoverySignals.refresh_group!(id) }
  end

  include SoftDelete
  include Flaggable
  include Starrable

  scope :public_event_links, -> {
    where("topics.event_id IS NULL OR topics.event_id IN (?)", Event.publicly_discoverable.with_track_access(nil).select(:id))
  }

  # Use the same author and manager exceptions as RepliesController, in one
  # query for the entire page. Never write personal totals to the shared cache.
  scope :with_reply_totals, ->(viewer) {
    if viewer
      replies = Reply.where("replies.topic_id = topics.id")
      unless viewer.platform_admin?
        managed = viewer.memberships.active.where(role: %w[manager owner]).select(:group_id)
        replies = replies.where("replies.flagged_at IS NULL OR replies.user_id = ? OR topics.group_id IN (?)", viewer.id, managed)
      end
      select("topics.*", "(#{replies.select('COUNT(*)').to_sql}) AS viewer_reply_total")
    else
      all
    end
  }

  def assign_post_title(attrs)
    if attrs.key?(:title) || attrs.key?(:title_explicit)
      self.title_explicit = if attrs[:title].blank?
        false
      elsif attrs.key?(:title_explicit)
        ActiveModel::Type::Boolean.new.cast(attrs[:title_explicit])
      elsif attrs[:title] != content.to_s.first(40)
        true
      end
    end
    if title_explicit == false
      return self.title = nil if content.blank? && image_url.blank?
      text = list_media[:text].strip
      self.title = text.blank? || text.match?(%r{\Ahttps?://\S+\z}) ? "图片分享" : text.first(40)
    end
  end

  def list_media
    lines = content.to_s.rstrip.split("\n")
    images = []
    while (match = /\A!\[Surf 帖子附件\]\(([^\s]+)\)\z/.match(lines.last.to_s.strip))
      images.unshift(match[1])
      lines.pop
      lines.pop while lines.last == ""
    end
    {text: lines.join("\n"), images: ([image_url.presence] + images).compact.uniq.first(9)}
  end

  MAX_CONTENT   = 64.kilobytes
  MAX_TAGS      = 10
  MAX_TAG_CHARS = 32

  # Copied from homeland: a reply stops bumping a topic that is over a month
  # old. It is anti-necroposting, and it also keeps the write hotspot on the
  # sort index confined to recent rows.
  BUMP_WINDOW = 1.month

  belongs_to :event, optional: true
  belongs_to :group
  belongs_to :category, counter_cache: false
  belongs_to :user
  belongs_to :last_reply, class_name: "Reply", optional: true
  belongs_to :last_reply_user, class_name: "User", optional: true
  has_many :replies, dependent: :destroy

  validates :title, presence: true, length: { maximum: 200 }
  validates :content, length: { maximum: MAX_CONTENT }, allow_blank: true
  validate  :tags_within_limits
  # group_id is denormalised off category so the group-level list needs no
  # join. That makes disagreement possible, so it is checked on every save:
  # without this, one move could relocate a topic into another community.
  validate :event_belongs_to_group
  validate  :category_belongs_to_group

  before_validation :default_group_from_category, on: :create
  before_create { self.last_active_mark ||= Time.now.to_i }

  after_commit :refresh_category_counts!, on: %i[create destroy]

  scope :pinned,    -> { where.not(pinned_at: nil) }
  scope :unpinned,  -> { where(pinned_at: nil) }
  scope :recently_active, -> { order(last_active_mark: :desc, id: :desc) }

  # Board visibility (1.2). Composed with Flaggable's .visible_to (flag
  # visibility, 1.3); both are needed — one answers "may this person see the
  # board", the other "may they see this particular topic".
  scope :in_visible_categories, ->(user) {
    where(category_id: Category.visible_to(user).select(:id))
  }

  def closed? = closed_at.present?
  def pinned? = pinned_at.present?

  # Sole writer of the last-reply cache and replies_count. Everything that
  # creates, deletes, restores, flags or unflags a reply calls this; nothing
  # else touches those columns.
  #
  # Recomputed, never incremented — soft delete and flagging both go through
  # update_columns and fire no callbacks, so an incrementing counter drifts.
  def refresh_last_reply!
    live = replies.not_flagged.chronological
    last = live.last
    attrs = {
      replies_count:      live.count,
      last_reply_id:      last&.id,
      last_reply_user_id: last&.user_id,
      replied_at:         last&.created_at,
      updated_at:         Time.current
    }
    # Bump only while the topic is young enough; see BUMP_WINDOW.
    attrs[:last_active_mark] = Time.now.to_i if last && created_at > BUMP_WINDOW.ago
    update_columns(attrs)
  end

  def after_flag_change!
    refresh_category_counts!
    DiscoverySignals.refresh_group!(group_id)
  end

  def soft_delete!(by: nil)
    result = super
    DiscoverySignals.refresh_group!(group_id)
    result
  end

  def restore!
    result = super
    DiscoverySignals.refresh_group!(group_id)
    result
  end

  private

  def event_belongs_to_group
    errors.add(:event, "must belong to the same group") if event && event.group_id != group_id
  end

  def default_group_from_category
    self.group_id ||= category&.group_id
  end

  def category_belongs_to_group
    return if category.nil? || group_id.nil?

    errors.add(:category, "belongs to another group") if category.group_id != group_id
  end

  def tags_within_limits
    list = tags || []
    errors.add(:tags, "cannot have more than #{MAX_TAGS} entries") if list.size > MAX_TAGS
    return unless list.any? { |t| t.to_s.length > MAX_TAG_CHARS }

    errors.add(:tags, "each tag is at most #{MAX_TAG_CHARS} characters")
  end

  def refresh_category_counts!
    category&.refresh_topics_count!
  end
end

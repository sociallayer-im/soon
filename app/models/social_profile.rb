# A member's card inside one community ("社区名片", design/SOCIAL_PROFILE.md):
# who they are, what they offer, what they are looking for and whom they would
# like to meet. One per (group, user). Name and avatar come from the user.
#
# States are nullable timestamps, as on Topic and Poll:
#   published_at — nil is a draft, visible only to its author
#   hidden_at    — taken down by a group manager
#
# The tag vocabulary is Sola Agent's (sola-agent/src/profile-v2.ts ROLE_TAGS /
# FIELD_TAGS) so the agent can read and write these cards without a mapping.
# Change both together.
class SocialProfile < ApplicationRecord
  ROLE_TAGS = %w[founder engineer designer researcher investor product student artist
                 marketing operator creator].freeze
  FIELD_TAGS = %w[ai hardware robotics web3 biotech health education media games climate
                  finance social_impact consumer enterprise art].freeze
  MAX_ROLE_TAGS  = 3
  MAX_FIELD_TAGS = 5
  MAX_LINKS      = 8
  SOURCES = %w[page agent].freeze
  # Fields a search term is matched against.
  SEARCHABLE = %w[headline intro offering seeking want_to_meet].freeze

  belongs_to :group
  belongs_to :user

  validates :user_id, uniqueness: { scope: :group_id }
  validates :headline, length: { maximum: 120 }
  validates :intro, length: { maximum: 2000 }
  validates :offering, :seeking, length: { maximum: 1000 }
  validates :want_to_meet, length: { maximum: 500 }
  validates :source, inclusion: { in: SOURCES }
  validates :role_tags, length: { maximum: MAX_ROLE_TAGS, message: "at most #{MAX_ROLE_TAGS}" }
  validates :field_tags, length: { maximum: MAX_FIELD_TAGS, message: "at most #{MAX_FIELD_TAGS}" }
  validate :links_are_web_urls
  validate :has_content_to_publish, if: :published?

  # Tags outside the vocabulary are dropped rather than rejected: a client
  # (or the agent) on an older word list should still be able to save.
  before_validation do
    self.role_tags  = normalize_tags(role_tags, ROLE_TAGS)
    self.field_tags = normalize_tags(field_tags, FIELD_TAGS)
    self.links = (links || {}).to_h.transform_keys(&:to_s).transform_values { |v| v.to_s.strip }.reject { |_, v| v.blank? }
  end

  scope :published, -> { where.not(published_at: nil) }
  scope :not_hidden, -> { where(hidden_at: nil) }
  # Published, not taken down, and its author still an active member: someone
  # who leaves (or whose membership lapses) drops out of the list without
  # losing the card, and is back on rejoining.
  scope :listed, ->(include_hidden: false) {
    (include_hidden ? published : published.not_hidden).where(
      "EXISTS (SELECT 1 FROM memberships m WHERE m.user_id = social_profiles.user_id " \
      "AND m.group_id = social_profiles.group_id AND (m.expires_at IS NULL OR m.expires_at > ?))", Time.current
    )
  }

  def self.search(term)
    term = term.to_s.strip
    return all if term.blank?

    like = "%#{sanitize_sql_like(term)}%"
    where(SEARCHABLE.map { |f| "#{f} ILIKE :q" }.join(" OR "), q: like)
  end

  def published? = published_at.present?
  def hidden? = hidden_at.present?

  private

  def normalize_tags(values, vocabulary)
    Array(values).map { |v| v.to_s.strip.downcase }.select { |v| vocabulary.include?(v) }.uniq
  end

  def links_are_web_urls
    if links.size > MAX_LINKS
      errors.add(:links, "at most #{MAX_LINKS}")
      return
    end
    links.each do |name, url|
      errors.add(:links, "#{name} is too long") if name.length > 40 || url.length > 500
      parsed = URI.parse(url) rescue nil
      errors.add(:links, "#{name} must be an http(s) URL") unless parsed.is_a?(URI::HTTP) && parsed.host.present?
    end
  end

  # An empty published card is a blank tile in everyone's list.
  def has_content_to_publish
    return if headline.present? || intro.present?

    errors.add(:base, "add a headline or an introduction before publishing")
  end
end

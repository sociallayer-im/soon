class OauthApplication < ApplicationRecord
  surf_visible_by(:group_id) { |ids| ids + [nil] }

  scope :for_provider, -> { where(provider: OauthConfig.provider) }
  attribute :provider, :string, default: -> { OauthConfig.provider }
  belongs_to :owner, class_name: "User", foreign_key: "owner_id"
  belongs_to :group, optional: true
  has_many :oauth_authorization_codes, foreign_key: "application_id", dependent: :destroy
  has_many :oauth_access_tokens, foreign_key: "application_id", dependent: :destroy
  has_many :oauth_refresh_tokens, foreign_key: "application_id", dependent: :destroy
  has_many :oauth_grants, foreign_key: "application_id", dependent: :destroy

  # Every scope this deployment can issue. Phase 1 opens all of them
  # (design/OAUTH_PROVIDER_PLAN.md §8) — an app still only gets what its own
  # allowed_scopes list, the user's consent, AND Pundit all permit.
  VALID_SCOPES = %w[
    openid profile email phone wallet
    groups:read events:read badges:read tickets:read
    events:write social_profile:read social_profile:write
  ].freeze

  # Scopes only Sola serves. Sola and Surf share OAuth applications (same
  # table), so an app registered or updated on Sola may hold these, and saving
  # it here must not fail on them. Surf never advertises or grants them: the
  # authorize request is still checked against VALID_SCOPES alone.
  SOLA_ONLY_SCOPES = %w[events:write social_profile:read social_profile:write].freeze

  # What an authorize request may ask for on this deployment. Surf serves
  # none of the Sola-only scopes, and skips consent, so it must not grant them.
  def self.grantable_scopes
    OauthConfig.provider == "surf" ? VALID_SCOPES - SOLA_ONLY_SCOPES : VALID_SCOPES
  end

  # Anyone with an account may register an app and activate it without review,
  # so the consent screen is the only thing standing between a user and a
  # phishing client. A name that reads as first-party defeats it entirely —
  # "Social Layer 登录" asking for tickets:read is indistinguishable from us.
  # Platform admins are exempt because they are who register the real ones.
  # Word-bounded, not substring: a bare /sola/i would also reject "Solana
  # Wallet" and "Solar Punk Club", which impersonate nothing.
  RESERVED_NAME_PATTERNS = [
    /\bsola\b/i, /social\s*layer/i, /\bjuluo\b/i, /聚落/, /社交层/
  ].freeze

  # Per-owner cap, so the免审核 registration path can't be used to mass-produce
  # lookalike clients faster than anyone can disable them.
  MAX_PER_OWNER = 10

  validates :name, presence: true, length: { maximum: 100 }
  validates :client_id, presence: true, uniqueness: true
  validates :status, inclusion: { in: %w[draft active disabled] }
  # Optional accent for the hosted sign-in pages (#rrggbb); blank = Surf default.
  validates :accent_color, format: { with: /\A#[0-9a-f]{6}\z/ }, allow_blank: true
  normalizes :accent_color, with: ->(value) { value.to_s.strip.downcase.presence }
  validates :redirect_uris, presence: true, if: -> { status == "active" }
  validate :redirect_uris_are_valid
  validate :scopes_are_known
  validate :name_is_not_impersonating
  validate :owner_within_app_limit, on: :create
  # A confidential client without a secret could authenticate as itself with
  # nothing at all; a public one must not have a secret to leak.
  validates :client_secret_digest, presence: true, if: :confidential?
  validates :client_secret_digest, absence: true, unless: :confidential?

  before_validation :generate_client_id, on: :create

  # A new app may request every scope unless its owner narrows the list:
  # scopes are opt-in per user on the consent screen anyway, and the app list
  # only bounds what may be asked for (design/SOCIAL_PROFILE.md §8.5). A
  # non-empty list given at creation is kept as given.
  after_initialize do
    self.allowed_scopes = VALID_SCOPES.dup if new_record? && !allowed_scopes_changed? && allowed_scopes.blank?
  end

  scope :active, -> { where(status: "active") }

  # http and https are both accepted. A fragment is not: it never reaches the
  # token endpoint, and it is where a second target hides from an exact match.
  def self.redirect_uri_valid?(uri)
    parsed = URI.parse(uri.to_s)
    return false unless parsed.is_a?(URI::HTTP)
    return false if parsed.host.blank? || parsed.fragment.present?
    %w[http https].include?(parsed.scheme)
  rescue URI::InvalidURIError
    false
  end

  def self.create_with_secret(attrs)
    raw_secret = attrs[:confidential] == false ? nil : SecureRandom.hex(32)
    app = new(attrs)
    app.client_secret_digest = BCrypt::Password.create(raw_secret) if raw_secret
    app.save!
    [ app, raw_secret ]
  end

  def rotate_secret!
    raise ArgumentError, "public clients have no secret" unless confidential?
    raw_secret = SecureRandom.hex(32)
    update!(client_secret_digest: BCrypt::Password.create(raw_secret))
    raw_secret
  end

  def authenticate_secret(secret)
    return false unless confidential?
    return false if secret.blank?
    BCrypt::Password.new(client_secret_digest).is_password?(secret)
  end

  # Exact string match, deliberately: prefix or wildcard matching on redirect
  # URIs is the classic way authorization codes get delivered to an attacker's
  # path on an otherwise legitimate host.
  def redirect_uri_allowed?(uri)
    uri.present? && redirect_uris.include?(uri)
  end

  def scopes_allowed?(requested)
    (Array(requested) - allowed_scopes).empty?
  end

  # Disabling must kill live sessions, not just prevent new ones — with no
  # review process this is the only lever against an app already in the wild.
  #
  # It also records that an admin did it (the owner can't change status while
  # that is set) and drops the users' consent records, so that even after an
  # admin lifts the block nobody is signed back in without a consent screen.
  def disable!
    transaction do
      update!(status: "disabled", disabled_by_admin_at: Time.current)
      revoke_all_tokens!
      oauth_grants.delete_all
    end
  end

  # Lifts an admin block. The app stays disabled; its owner decides whether to
  # reactivate it.
  def lift_admin_block!
    update!(disabled_by_admin_at: nil)
  end

  def disabled_by_admin?
    disabled_by_admin_at.present?
  end

  def revoke_all_tokens!
    oauth_access_tokens.where(revoked_at: nil).find_each(&:revoke!)
    oauth_refresh_tokens.where(revoked_at: nil).find_each(&:revoke!)
  end

  private

  def generate_client_id
    self.client_id ||= "sola_#{SecureRandom.hex(16)}"
  end

  def redirect_uris_are_valid
    bad = Array(redirect_uris).reject { |u| self.class.redirect_uri_valid?(u) }
    return if bad.empty?
    errors.add(:redirect_uris, "must be http or https, with a host and no fragment: #{bad.join(', ')}")
  end

  def scopes_are_known
    unknown = Array(allowed_scopes) - VALID_SCOPES - SOLA_ONLY_SCOPES
    errors.add(:allowed_scopes, "unknown: #{unknown.join(', ')}") if unknown.any?
  end

  def name_is_not_impersonating
    return if name.blank?
    return if owner&.platform_admin?
    return unless RESERVED_NAME_PATTERNS.any? { |re| name.match?(re) }
    errors.add(:name, "may not contain a reserved platform name")
  end

  def owner_within_app_limit
    return if owner_id.blank?
    return if owner&.platform_admin?
    return if OauthApplication.where(owner_id: owner_id).count < MAX_PER_OWNER
    errors.add(:base, "at most #{MAX_PER_OWNER} applications per user")
  end
end

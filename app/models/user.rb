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
  # `dependent:` a UserMerger run on anyone who has ever authorized an app dies
  # with ActiveRecord::InvalidForeignKey.
  #
  # Consents and credentials are destroyed rather than repointed on purpose: a
  # merge must not hand a third party access to the surviving account. The
  # applications the user *owns* are repointed instead (UserMerger), since a
  # developer's clients should follow the developer.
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
  def self.admin_emails
    where(admin: true).where.not(email: [ nil, "" ]).distinct.pluck(:email)
  end

  private def has_login_identity
    return if [ email, phone, eth, sol, wechat_openid, wechat_unionid, wechat_mini_openid, wechat_web_openid ].any?(&:present?) || soda_identities.any? || wechat_miniprogram_identities.any?

    errors.add(:base, "must have an email, eth, sol, or wechat identity")
  end

  # Folds `other` into this account and destroys `other`. Internal only (no
  # API): run from a console or runner. Events, registrations, tickets and
  # orders, memberships (and so groups), badges, posts, messages and the rest
  # all move here; see UserMerger for exactly what moves and what does not.
  #
  # Where both accounts have a value only one may keep, say which with :self
  # (this account's) or :other — nothing changes until every such choice is
  # made, and a missing one raises UserMerger::ChoiceRequired naming both
  # values:
  #
  #   keeper.merge_account(dupe, name: :other, email: :self, phone: :other)
  #   keeper.merge_account(dupe, name: "new-handle", wechat: :other)
  #
  #   name:                          :self | :other | a new handle
  #   email:, phone:, eth:, sol:,    :self | :other
  #   telegram:, wechat:             (wechat = all four WeChat ids together)
  #
  # Where only one account has a value it is kept without asking. Profile
  # fields this account lacks (nickname, avatar, bio, social links, profile
  # data) are filled in from `other`.
  def merge_account(other, **choices)
    sides = { self: :into, other: :from }
    mapped = choices.to_h do |key, value|
      side = sides[value.to_s.to_sym] if value.is_a?(Symbol) || %w[self other].include?(value)
      raise ArgumentError, "#{key}: choose :self or :other" if key != :name && side.nil?
      [ key, side || value ]
    end
    UserMerger.call(from: other, into: self, **mapped)
  end

  # Looks a user up by primary key OR unique username — API paths accept either
  # (/users/0GA2... or /users/alice). Raises RecordNotFound like find.
  def self.resolve!(identifier)
    find_by(id: identifier) || find_by!(name: identifier)
  end
end

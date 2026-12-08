# A WiConnect venue's Wi-Fi sign-in, keyed by the Surf OAuth application its
# gateway uses (WiConnect binds one client_id per venue, so the client_id is
# the venue — no extra URL parameter).
#
#   group_ids     who may get onto the network: active owner/manager/member
#                 of these groups. Checked on every code and token, whichever
#                 way the person signed in (email or phone code, Soda WeChat).
#   auth_methods  the sign-in methods the hosted page offers, in order.
#   quick         the email-only "wifi_admission" shortcut (no code).
#
# docs: surf-mini/docs/wiconnect-venue-login.md
class WiconnectVenue
  MUSHENZHEN_GROUP_ID = "3mywjlvveoge2".freeze
  GROUP_706_ID = "3mz5yx5l5chbe".freeze

  Venue = Data.define(:name, :application_id, :group_ids, :auth_methods, :quick)

  VENUES = [
    # The original WiConnect client (sola_10040fb…), kept for mushenzhen.
    Venue.new(name: "mushenzhen", application_id: "3mz5yyvlmotv4", group_ids: [ MUSHENZHEN_GROUP_ID ].freeze,
              auth_methods: %w[email].freeze, quick: true),
    # Created 2026-12-08 (sola_a173d056…).
    Venue.new(name: "706", application_id: "3n45ex5oc2amh", group_ids: [ GROUP_706_ID ].freeze,
              auth_methods: %w[phone email wechat].freeze, quick: false)
  ].freeze

  # Every group any venue admits — what an admission token may ask about.
  ALL_GROUP_IDS = VENUES.flat_map(&:group_ids).uniq.freeze

  def self.for(app)
    return unless app && app.provider == "surf"

    VENUES.find { |venue| venue.application_id == app.id.to_s }
  end
end

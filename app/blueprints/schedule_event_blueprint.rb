# An event as a schedule view draws it: the card and nothing else
# (GET /events?view=schedule). Everything a card does not show — the group
# (the page has it), tickets and prices, the cover, the description — comes
# from GET /events/:id when the card is opened. A week of muShenzhen was 75 KB
# with EventBlueprint; this is about a quarter of that, and the query skips
# the group and ticket preloads.
class ScheduleEventBlueprint < Blueprinter::Base
  identifier :id

  fields :title, :start_time, :end_time, :timezone, :tags, :pinned, :recurring_id,
         :external_url, :meeting_url, :group_id

  field :owner do |event|
    owner = event.owner
    owner && { id: owner.id, name: owner.name, nickname: owner.nickname, image_url: owner.image_url }
  end
  association :track, blueprint: TrackRefBlueprint
  association :venue, blueprint: VenueRefBlueprint
  field :place do |event|
    place = event.place
    place && {
      name: place.name, latitude: place.latitude, longitude: place.longitude,
      place_id: place.data.is_a?(Hash) ? place.data["place_id"] : nil
    }
  end

  # The place to show and open in a map: the event's own, else its venue's.
  field(:map_place) { |event| event.map_place&.map_ref }

  # Viewer flags, as on EventBlueprint (see Api::BaseController#personalization_options).
  field :is_attending, if: ->(_n, _o, options) { options.key?(:attending_ids) } do |event, options|
    options[:attending_ids].include?(event.id)
  end
  field :is_starred, if: ->(_n, _o, options) { options.key?(:starred_ids) } do |event, options|
    options[:starred_ids].include?(event.id)
  end
  field :is_owner, if: ->(_n, _o, options) { options.key?(:viewer_id) } do |event, options|
    event.owner_id == options[:viewer_id]
  end
end

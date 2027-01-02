class CampaignBlueprint < Blueprinter::Base
  identifier :id
  field(:version) { |campaign| campaign.updated_at.iso8601(6) }
  field(:group_name) { |campaign| campaign.group.nickname.presence || campaign.group.name }
  fields :group_id, :owner_id, :title, :kicker, :introduction, :media,
    :resource_links, :status, :review_status, :created_at, :updated_at
  field :cover_url do |campaign|
    campaign.cover_url.presence || campaign.media.first&.fetch("url", nil)
  end
  field :review_reason do |campaign, options|
    campaign.review_reason if CampaignPolicy.new(options[:current_user], campaign).update?
  end
  field :can_edit do |campaign, options|
    CampaignPolicy.new(options[:current_user], campaign).update?
  end
  field :event_ids do |campaign, options|
    CampaignBlueprint.visible_event_ids(campaign, options)
  end
  # Association order and visibility are authoritative; never leak hidden IDs
  # from the stored array when an event becomes private after submission.
  field :positions do |campaign, options|
    CampaignBlueprint.visible_event_ids(campaign, options)
  end
  field :cities do |campaign, options|
    ids = campaign.events.merge(Event.visible_to(options[:current_user])).select(:group_id)
    Group.where(id: ids).where.not(city: [nil, ""]).distinct.order(:city).pluck(:city)
  end

  # These two response fields have the same visible order. Share one lookup
  # within this render rather than adding a query per campaign card.
  def self.visible_event_ids(campaign, options)
    cache = options[:campaign_visible_event_ids] ||= {}
    cache[[campaign.id, options[:current_user]&.id]] ||=
      campaign.events.merge(Event.visible_to(options[:current_user])).pluck(:id)
  end

end

class ActivityBlueprint < Blueprinter::Base
  # A notice about a post the viewer can no longer open (deleted, hidden, its
  # board or event no longer visible to them) keeps its kind but stops quoting
  # the post or event title (surf-mini#8).
  WITHHELD = "原内容已删除或无权查看".freeze

  def self.target_for(notice, options)
    viewer = options[:viewer]
    return unless viewer
    cache = options[:targets]
    return SiteNotifications.target(notice, viewer) unless cache
    cache.fetch(notice.id) { cache[notice.id] = SiteNotifications.target(notice, viewer) }
  end

  def self.withheld?(notice, options)
    notice.item_type == "Topic" && options[:viewer] && target_for(notice, options).nil?
  end

  identifier :id

  fields :action, :item_type, :item_id, :has_read, :created_at

  field :payload do |notice, options|
    payload = notice.payload.to_h
    withheld?(notice, options) ? {} : payload
  end
  field :target do |notice, options|
    target_for(notice, options)
  end
  field :title do |notice, options|
    next WITHHELD if withheld?(notice, options)
    notice.payload.to_h["title"] if notice.action.start_with?("surf/")
  end
  field :content do |notice, options|
    next unless notice.action.start_with?("surf/")

    withheld?(notice, options) ? WITHHELD : notice.payload.to_h["body"]
  end

  association :initiator, blueprint: UserBlueprint
end

# Shared city normalization and selectable city catalogue.
#
# A group's `city` is the source of truth for which city it belongs to.
# `groups.browse_city` is a derived copy kept by Group's before_validation,
# but this database is shared: sola.day's API (soon main) also writes `city`
# and knows nothing about browse_city, and so does any script or SQL. Groups
# whose city arrived that way had browse_city = NULL and vanished from every
# city filter (2026-12-08: 706, muShenzhen and Herstory). So filters match on
# `city` itself, normalized in SQL exactly as `normalize` does in Ruby, and
# browse_city is only kept in step (`backfill_browse_city!`) for anything that
# still reads it.
class DiscoveryCity
  ALIASES = {"shanghai"=>"上海", "beijing"=>"北京", "hangzhou"=>"杭州", "shenzhen"=>"深圳", "guangzhou"=>"广州", "chengdu"=>"成都", "dali"=>"大理", "xian"=>"西安", "overseas"=>"海外", "online"=>"线上"}.freeze
  # Product-maintained catalogue, independent of free-form legacy Group cities.
  OPTIONS = %w[上海 深圳 杭州 大理 成都 西安 海外 线上].freeze

  # `normalize` before the alias lookup, in SQL: trim whitespace, drop a
  # trailing 市, lowercase. (Ruby lowercases first; 市 has no case, so the
  # order does not matter.)
  def self.normalized_sql(column)
    "lower(regexp_replace(regexp_replace(#{column}, '^\\s+|\\s+$', '', 'g'), '市$', ''))"
  end
  NORMALIZED_CITY_SQL = normalized_sql("groups.city").freeze

  def self.options
    OPTIONS.dup
  end

  def self.normalize(value)
    city = value.to_s.strip.downcase.sub(/市\z/, "")
    ALIASES.fetch(city, city).presence
  end

  # Groups whose `city` normalizes to the same city as `value` — "上海",
  # "上海市", " Shanghai " all match "上海". `value` blank matches nothing.
  def self.groups_in(value, scope = Group.all)
    spellings = spellings(value)
    return scope.none unless spellings

    scope.where("#{NORMALIZED_CITY_SQL} IN (?)", spellings)
  end

  # Events in a city: their own `city` matches, or their group's does — the
  # event list's long-standing rule, now with the same normalization as the
  # discovery screens so a city picker gives the same answer everywhere.
  def self.events_in(value, scope = Event.all)
    spellings = spellings(value)
    return scope.none unless spellings

    scope.where("#{normalized_sql('events.city')} IN (:spellings) OR events.group_id IN (:groups)",
                spellings: spellings, groups: groups_in(value).select(:id))
  end

  # Every lowercase spelling that normalizes to `value`'s city, or nil.
  def self.spellings(value)
    city = normalize(value)
    [city, *ALIASES.select { |_, canonical| canonical == city }.keys].uniq if city
  end

  # Brings groups.browse_city in line with groups.city. Returns the changes
  # as [id, name, city, from, to]; writes them only with apply: true.
  # Idempotent: a second run finds nothing to change. update_columns, so
  # updated_at and the groups' discovery ordering are left alone.
  def self.backfill_browse_city!(apply: false)
    changes = Group.unscoped.order(:id).pluck(:id, :name, :city, :browse_city).filter_map do |id, name, city, current|
      wanted = normalize(city)
      [id, name, city, current, wanted] unless wanted == current
    end
    if apply
      changes.each { |id, _, _, _, wanted| Group.unscoped.where(id: id).update_all(browse_city: wanted) }
    end
    changes
  end
end

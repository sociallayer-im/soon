# Global search: public events by title, active groups, active users
# (design/SEARCH_PLAN.md §2). Each finder returns one page of ids in rank
# order; callers load and render the records themselves.
#
# Ranking, best first, within each type:
#   events  not ended > ended, then exact title > title prefix > whole word >
#           substring (word_similarity breaks ties), then the nearest start:
#           upcoming soonest first, ended most recent first. A recurring
#           series shows once, as its best-ranked occurrence.
#   groups  exact handle/nickname > prefix > substring, then member count.
#   users   exact handle > handle/nickname prefix > substring, then most
#           recently active.
class SiteSearch
  MIN_LENGTH = 2
  MAX_LENGTH = 100
  # Totals stop here; the UI shows "1000+".
  COUNT_CAP = 1000

  # Rank columns produced by event_matches_sql; shared by the series pick and
  # the final order so the representative of a series is its best-ranked row.
  EVENT_RANK = "ended, tier, sim DESC, time_key".freeze

  # upcoming / ended: events only, how the total splits.
  Page = Struct.new(:ids, :extras, :total, :upcoming, :ended, keyword_init: true)

  attr_reader :keyword

  def initialize(keyword)
    @keyword = keyword.to_s.strip.first(MAX_LENGTH)
  end

  def searchable?
    keyword.length >= MIN_LENGTH
  end

  # Short Latin keywords (AI, DAO, ETH) match whole words only, or "AI" would
  # find "Chiang Mai". Longer keywords and anything non-Latin match anywhere.
  def whole_word?
    keyword.match?(/\A[a-z0-9]{1,3}\z/i)
  end

  # --- events -------------------------------------------------------------

  # => Page with ids in rank order, extras { id => recurring_count }, the
  # number of matching series, and how many of those have not ended. One scan
  # gives the page and the totals.
  def events(base, limit:, offset: 0)
    series = event_series_sql(base)
    rows = Event.connection.select_rows(<<~SQL)
      SELECT id, series_count, count(*) OVER (), count(*) FILTER (WHERE NOT ended) OVER ()
      FROM (#{series}) r
      ORDER BY #{EVENT_RANK}, id
      LIMIT #{limit.to_i} OFFSET #{offset.to_i}
    SQL
    total, upcoming = rows.first&.last(2) ||
      (offset.positive? ? Event.connection.select_rows("SELECT count(*), count(*) FILTER (WHERE NOT ended) FROM (#{series}) r").first : [ 0, 0 ])
    Page.new(ids: rows.map(&:first), extras: rows.to_h { |id, count, *| [ id, count.to_i ] },
      total: capped(total), upcoming: capped(upcoming), ended: capped(total.to_i - upcoming.to_i))
  end

  # Events whose title matches, every occurrence kept: the group event list's
  # search box, which shows all of a group's events, upcoming then ended.
  def match_titles(scope)
    scope = scope.where("events.title ILIKE ?", like)
    whole_word? ? scope.where("events.title ~* ?", word_regex) : scope
  end

  # The event ranking above as an ORDER BY, for a relation of events.
  def event_order
    Arel.sql("#{EVENT_ENDED}, #{event_tier}, #{event_similarity} DESC, #{EVENT_TIME_KEY}, events.id")
  end

  # --- groups -------------------------------------------------------------

  def groups(limit:, offset: 0)
    ranked(group_matches, "#{group_tier}, groups.memberships_count DESC, groups.id", limit, offset)
  end

  # --- users --------------------------------------------------------------

  def users(limit:, offset: 0)
    ranked(user_matches, "#{user_tier}, users.updated_at DESC NULLS LAST, users.id", limit, offset)
  end

  private

  # One row per matching public event, with its rank inputs.
  def event_matches_sql(base)
    match_titles(base.unscope(:select, :includes, :order))
      .select(<<~SQL.squish)
        events.id,
        COALESCE(events.recurring_id, events.id) AS series,
        #{EVENT_ENDED} AS ended,
        #{event_tier} AS tier,
        #{event_similarity} AS sim,
        #{EVENT_TIME_KEY} AS time_key,
        COUNT(*) OVER (PARTITION BY COALESCE(events.recurring_id, events.id)) AS series_count
      SQL
      .to_sql
  end

  EVENT_ENDED = "(events.end_time < now())".freeze
  # Upcoming: soonest first. Ended: most recent first.
  EVENT_TIME_KEY = <<~SQL.squish.freeze
    (CASE WHEN events.end_time < now()
          THEN -EXTRACT(EPOCH FROM events.start_time)
          ELSE EXTRACT(EPOCH FROM events.start_time) END)
  SQL

  def event_tier
    tier_sql(exact: [ "events.title" ], prefix: [ "events.title" ], word: "events.title")
  end

  def event_similarity
    "word_similarity(#{quoted}, events.title)"
  end

  def event_series_sql(base)
    <<~SQL
      SELECT DISTINCT ON (series) id, series_count, ended, tier, sim, time_key
      FROM (#{event_matches_sql(base)}) m
      ORDER BY series, #{EVENT_RANK}, id
    SQL
  end

  def group_matches
    Group.where(active: true).where("groups.name ILIKE :q OR groups.nickname ILIKE :q", q: like)
  end

  def group_tier
    tier_sql(exact: %w[groups.name groups.nickname], prefix: %w[groups.name groups.nickname])
  end

  def user_matches
    User.publicly_discoverable.where("users.name ILIKE :q OR users.nickname ILIKE :q", q: like)
  end

  def user_tier
    tier_sql(exact: %w[users.name], prefix: %w[users.name users.nickname])
  end

  # 0 exact, 1 prefix, 2 whole word (when a word column is given), 3 the rest.
  def tier_sql(exact:, prefix:, word: nil)
    lower = Event.connection.quote(keyword.downcase)
    starts = Event.connection.quote("#{Event.sanitize_sql_like(keyword)}%")
    branches = [
      "WHEN #{exact.map { |c| "lower(#{c}) = #{lower}" }.join(' OR ')} THEN 0",
      "WHEN #{prefix.map { |c| "#{c} ILIKE #{starts}" }.join(' OR ')} THEN 1"
    ]
    branches << "WHEN #{word} ~* #{Event.connection.quote(word_regex)} THEN 2" if word
    "(CASE #{branches.join(' ')} ELSE 3 END)"
  end

  # One page in rank order, with the total from the same scan.
  def ranked(scope, order, limit, offset)
    rows = scope.order(Arel.sql(order)).limit(limit).offset(offset).pluck(:id, Arel.sql("count(*) OVER ()"))
    total = rows.first&.last || (offset.positive? ? scope.count : 0)
    Page.new(ids: rows.map(&:first), extras: {}, total: capped(total))
  end

  def count_sql(sql)
    Event.connection.select_value("SELECT count(*) FROM (#{sql}) c")
  end

  def capped(total)
    [ total.to_i, COUNT_CAP ].min
  end

  def like
    "%#{Event.sanitize_sql_like(keyword)}%"
  end

  def quoted
    Event.connection.quote(keyword)
  end

  # PostgreSQL word boundaries around the keyword, with regex syntax escaped.
  def word_regex
    "\\m#{keyword.gsub(/[^[:alnum:]\s]/) { |c| "\\#{c}" }}\\M"
  end
end

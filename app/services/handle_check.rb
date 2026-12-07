# "Can this handle be taken?" — asked while someone types a group's or their
# own handle, so the screen can say exactly what is wrong (or that it is free)
# before anything is submitted. It applies the same rules a save does
# (HandleName: shape, reserved words, the shared user/group registry), so a
# handle shown as available here is one the save will accept.
#
# `reason` is one of REASONS — a code, not prose: the frontend owns the words,
# in both languages. A handle that is taken or reserved comes with a few free
# alternatives built from it.
class HandleCheck
  REASONS = %w[blank invalid_characters too_short too_long hyphen_edge hyphen_repeat reserved taken].freeze
  MIN_LENGTH = 6
  MAX_LENGTH = 20
  SUGGESTION_COUNT = 3

  Result = Data.define(:name, :available, :reason, :suggestions) do
    def as_json(*) = { name:, available:, reason:, suggestions: }
  end

  # `owner`: the user or group the handle is for, when it already exists — its
  # own current handle is not "taken".
  def self.call(name, owner: nil) = new(name, owner).call

  def initialize(name, owner)
    @name = name.to_s
    @owner = owner
  end

  def call
    reason = shape_reason(@name) || (reserved?(@name) && "reserved") || (taken?(@name) && "taken") || nil
    suggestions = %w[reserved taken].include?(reason) ? suggestions_for(@name) : []
    Result.new(name: @name, available: reason.nil?, reason:, suggestions:)
  end

  private

  def shape_reason(name)
    return "blank" if name.blank?
    return "invalid_characters" if name.match?(/[^a-z0-9-]/)
    return "too_short" if name.length < MIN_LENGTH
    return "too_long" if name.length > MAX_LENGTH
    return "hyphen_edge" if name.start_with?("-") || name.end_with?("-")
    return "hyphen_repeat" if name.include?("--")

    # Every way the shape can fail is named above; this keeps the two in step
    # if HandleName::FORMAT ever changes without this file.
    "invalid_characters" unless name.match?(HandleName::FORMAT)
  end

  def reserved?(name) = HandleName::RESERVED.include?(name)

  # The registry (domains) is what a save checks; the two tables are checked
  # as well because a few legacy rows predate it.
  def taken?(name)
    return false if @owner && @owner.name == name

    Domain.where(name:).exists? || User.where(name:).exists? || Group.where(name:).exists?
  end

  def suggestions_for(name)
    base = name.sub(/-+\z/, "")[0, MAX_LENGTH - 5]
    year = Time.current.year
    candidates = [ "#{base}-#{year}", "#{base}-hub", "#{base}-club", "#{base}-team", "#{base}-#{year + 1}" ] +
                 Array.new(5) { "#{base}-#{rand(10..99)}" }
    candidates.uniq.select { |c| shape_reason(c).nil? && !reserved?(c) && !taken?(c) }.first(SUGGESTION_COUNT)
  end
end

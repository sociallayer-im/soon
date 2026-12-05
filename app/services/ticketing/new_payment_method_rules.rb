module Ticketing
  # Rules that apply only to a payment rail being ADDED to a ticket — a new
  # method, or a saved one switched onto another chain. A rail a ticket already
  # sells on is left alone, so tickets created before a rule existed keep
  # working and stay editable.
  #
  #   stripe   only a manager or owner of the event's group may add a card
  #            price. (WeChat has its own, stricter check in the controllers.)
  #   polygon  no longer offered for new crypto prices; buyers can still pay
  #            on tickets that already list it.
  #
  # And two that guard where crypto money goes:
  #
  #   wallet   only the event owner or a group manager/owner may set up a
  #            crypto price or change its wallet, token or chains. Co-hosts can
  #            edit tickets, but must not be able to point revenue at
  #            themselves (card money is pinned to the owner's key the same way).
  #   pending  while an order on a crypto price is still awaiting payment, its
  #            wallet, token and chains cannot change and it cannot be removed:
  #            the buyer is paying what the method said when they ordered, and
  #            verification reads the method as it is now.
  class NewPaymentMethodRules
    MANAGER_ONLY_RAILS = %w[stripe].freeze
    RETIRED_CHAINS = %w[polygon].freeze

    # Returns an error message, or nil when every change is allowed.
    def self.error(event:, user:, attributes:, ticket: nil)
      new(event, user, ticket).error(attributes)
    end

    def initialize(event, user, ticket)
      @event = event
      @user = user
      @ticket = ticket
    end

    def error(attributes)
      # Nested attributes arrive as an array or as an index-keyed hash.
      list = attributes.is_a?(Array) || attributes.nil? ? Array(attributes) : attributes.to_h.values
      list = list.map { |attrs| attrs.to_h.with_indifferent_access }
      added = list.flat_map { |attrs| added_rails(attrs) }.uniq

      list.each do |attrs|
        existing = existing_method(attrs)
        if existing&.crypto_method? && crypto_destination_changed?(attrs, existing) && awaiting_payment?(existing)
          return "an order is still awaiting payment to this crypto price — its wallet, token and chains " \
                 "can change once that order is paid or expires"
        end
        if crypto_destination_set?(attrs, existing) && !event_owner_or_manager?
          return "only the event owner or a group manager may set a crypto payment wallet"
        end
      end

      if (added & MANAGER_ONLY_RAILS).any? && !group_manager?
        return "only a group manager or owner may add a card (Stripe) price"
      end
      if (retired = added & RETIRED_CHAINS).any?
        return "#{retired.join(', ')} is no longer offered for new crypto prices"
      end

      nil
    end

    private

    def destroying?(attrs) = ActiveModel::Type::Boolean.new.cast(attrs[:_destroy])

    def existing_method(attrs)
      return nil unless attrs[:id].present? && @ticket

      @ticket.payment_methods.find_by(id: attrs[:id])
    end

    # Removing it, or changing anything that decides what a buyer pays and to
    # whom. The price is not here: an order keeps the amount it was quoted.
    def crypto_destination_changed?(attrs, existing)
      return true if destroying?(attrs)

      differs = ->(key, saved) { attrs.key?(key) && attrs[key].to_s.strip.downcase != saved.to_s.strip.downcase }
      differs.(:receiver_address, existing.receiver_address) ||
        differs.(:token_name, existing.token_name) ||
        differs.(:token_address, existing.token_address) ||
        rails_of(attrs.key?(:chain) ? attrs[:chain] : existing.chain,
                 attrs.key?(:chains) ? attrs[:chains] : existing.chains).sort !=
          rails_of(existing.chain, existing.chains).sort
    end

    # A new crypto method, or a saved one whose destination changes.
    def crypto_destination_set?(attrs, existing)
      return false if destroying?(attrs)
      return existing.crypto_method? && crypto_destination_changed?(attrs, existing) if existing

      rails = rails_of(attrs[:chain], attrs[:chains])
      rails.any? && (rails & PaymentMethod::FIAT_CHAINS).empty? && attrs[:kind].to_s != "credit"
    end

    def awaiting_payment?(method)
      TicketItem.where(payment_method_id: method.id, status: "pending")
                .where("reserved_until > ?", Time.current).exists?
    end

    def added_rails(attrs)
      return [] if destroying?(attrs)

      rails = rails_of(attrs[:chain], attrs[:chains])
      existing = existing_method(attrs)
      return rails unless existing

      # A key left out of the params keeps its saved value.
      chain = attrs.key?(:chain) ? attrs[:chain] : existing.chain
      chains = attrs.key?(:chains) ? attrs[:chains] : existing.chains
      rails_of(chain, chains) - rails_of(existing.chain, existing.chains)
    end

    def rails_of(chain, chains)
      ([ chain ] + Array(chains)).map(&:to_s).reject(&:blank?).uniq
    end

    def event_owner_or_manager?
      (@user && @event.owner_id == @user.id) || group_manager?
    end

    def group_manager?
      return false unless @user && @event.group

      @event.group.memberships.exists?(user_id: @user.id, role: %w[manager owner])
    end
  end
end

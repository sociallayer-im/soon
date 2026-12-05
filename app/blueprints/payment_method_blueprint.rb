class PaymentMethodBlueprint < Blueprinter::Base
  identifier :id

  fields :chain, :kind, :token_name, :token_address, :receiver_address, :price, :protocol, :chains

  # Resolved for every chain the method lists, so the buyer's wallet is never
  # left without a token contract (the ticket form only stores a token name).
  field :chain_token_addresses, &:resolved_chain_token_addresses

  # Fiat only (nil for crypto, whose unit is token_name). The frontend renders
  # the price from this, so a missing value would silently show ¥ amounts as $.
  field :currency

  # Which key collects (an id only — the key itself never leaves the server);
  # the ticket editor needs it to show the current selection.
  field :stripe_setting_id
end

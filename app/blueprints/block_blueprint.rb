class BlockBlueprint < Blueprinter::Base
  identifier :id
  fields :target_user_id, :created_at
  # Public view only: the block list in direct-message settings shows who.
  association :target_user, blueprint: UserBlueprint
end

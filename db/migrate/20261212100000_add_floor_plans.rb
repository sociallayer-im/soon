class AddFloorPlans < ActiveRecord::Migration[8.1]
  def change
    # A group's floor plan, drawn by the frontend; see FloorPlan.
    add_column :groups, :floor_plan, :jsonb, if_not_exists: true
    # The area of the floor plan that is this venue.
    add_column :venues, :floor_plan_zone, :string, if_not_exists: true
    # Shown on the floor plan and the venue list, but events cannot book it.
    add_column :venues, :bookable, :boolean, default: true, null: false, if_not_exists: true
  end
end

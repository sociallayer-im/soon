class AddFloorPlanSvg < ActiveRecord::Migration[8.1]
  def change
    # groups.floor_plan's static layer (walls, labels) drawn once as SVG and
    # served as a long-cached image; see FloorPlan.render_svg.
    add_column :groups, :floor_plan_svg, :text, if_not_exists: true
  end
end

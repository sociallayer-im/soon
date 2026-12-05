class CouponPolicy < ApplicationPolicy
  def manage? = owner?(record.event) || group_admin?(record.event.group)
end

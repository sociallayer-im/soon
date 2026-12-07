# The Surf WeChat mini program shows API errors to users verbatim, in a
# Chinese-only UI. Registration and ticketing follow main now, whose errors are
# English (and shared with sola.day), so the user-facing ones are translated
# here for requests from the mini program. WeChat sets the Referer of every
# mini-program request to https://servicewechat.com/<appid>/..., and the
# client cannot change it.
#
# Exact-match only: anything not listed passes through unchanged, and the
# mini program's own fallback (packages/core/src/locale.ts) handles it.
module MiniProgramErrorText
  ZH = {
    "User can only participate once per event" => "你已报名该活动",
    "event is full" => "活动名额已满",
    "exceed venue capacity" => "场地人数已满",
    "registration is closed" => "活动尚未开放报名或报名已结束",
    "event closed" => "活动报名已结束",
    "register through an event ticket" => "请选择票种后报名",
    "register through an event ticket; pending registrations require organizer approval" => "请选择票种后报名，审核及支付完成后将自动确认",
    "submit a new application to register" => "请重新提交报名申请",
    "submit the application form to register" => "请先填写报名表",
    "missing required form fields" => "请填写报名表中的必填项",
    "registration requires approval; submit an application" => "该活动需要审核，请提交报名申请",
    "waitlisted participants must wait for an available seat" => "你在候补名单中，请等待空出名额",
    "registration is awaiting approval — payment is not available until then" => "报名审核通过后才能支付",
    "registration is no longer active" => "报名已失效，请重新报名",
    "This account has been deactivated" => "该账号已注销",
    "refund required before cancel" => "请先提交退出与退款申请，退款成功后会自动退出活动",
    "manage confirmed tickets on the event page" => "请在活动页面管理已确认的票券",
    "participant is not pending" => "该报名已处理，请刷新列表",
    "participant is not pending or waitlisted" => "该报名已处理，请刷新列表",
    "the participant needs a group pass valid for this event" => "该用户需要持有适用于此活动的群组通行证",
    "the participant needs a group pass valid for this private track" => "该用户需要持有适用于此专场的群组通行证",
    "a group pass valid for this private track is required" => "需要持有适用于此专场的群组通行证",
    "user is not a participant of this event" => "该用户尚未报名此活动",
    "registration is not confirmed" => "报名未审核通过或已取消",
    "ticket is unpaid or no longer valid" => "票券尚未支付或已失效",
    "run out of ticket" => "票已售罄",
    "ticket type not found" => "票种不存在",
    "you already have a paid order for this ticket" => "你已购买该票种",
    "you already have a registration or order for this event" => "你已报名或下单该活动",
    "you already have an unpaid order for this ticket" => "你有该票种的待支付订单，请先完成支付",
    "leave your current ticket waitlist before joining another" => "请先退出当前票种的候补",
    "waitlist is only available for paid event tickets" => "仅付费票种支持候补",
    "ticket_item is no longer payable" => "订单已失效，请重新下单",
    "ticket_item is not pending" => "订单不是待支付状态",
    "ticket_item not found" => "订单不存在",
    "wechat payment not confirmed" => "微信支付尚未确认，请稍后在订单中查看",
    "wechat pay is not configured for this ticket" => "该票种未开通微信支付",
    "coupon is not available" => "优惠码不可用",
    "coupon not found" => "优惠码不存在",
    "resolve the waitlist before adding tickets" => "请先处理候补名单再添加票种",
    "only a group manager or owner may set up a WeChat-paid ticket" => "只有群组管理员可以设置微信支付票种",
    "the event owner must be a group manager or owner for a WeChat-paid ticket" => "活动创建者须为群组管理员才能设置微信支付票种",
    "total_quantity must be a non-negative integer" => "票种数量须为非负整数",
    "quantity and total_quantity cannot be changed together" => "请勿同时修改剩余数量与总数量",
    "invalid refund amount" => "退款金额不正确",
    "a refund for this order is already in progress" => "该订单已有退款处理中，请刷新状态",
    "the collecting account is no longer available" => "原收款账户不可用，请联系平台处理",
    "order has no captured payment reference" => "订单缺少支付凭证，无法退款",
    "only card and WeChat orders can be refunded here" => "仅银行卡和微信支付订单可在此退款",
    "this group's WeChat Pay balance has already been withdrawn and cannot cover the refund" =>
      "该社群的微信支付余额已被提现，不足以支付这笔退款，待有新的微信支付收入后可再次退款",
    "refund amount is too small to cover the service fee" => "退款金额过小，不足以扣除服务费",
    "no withdrawable balance" => "暂无可提现余额（活动收入在活动结束后才可提现）",
    "Forbidden" => "你暂无权限执行此操作",
    "not authorized" => "你暂无权限执行此操作"
  }.freeze

  PREFIXES = {
    "total_quantity cannot be below reserved or sold tickets" => "票种总数量不能少于已售或已预留数量",
    "ticket_item is not refundable" => "该订单当前不可退款",
    "refund failed" => "退款失败，请稍后重试"
  }.freeze

  private

  def mini_program_request?
    request.referer.to_s.start_with?("https://servicewechat.com/")
  end

  def mini_program_text(message)
    return message unless message.is_a?(String) && mini_program_request?

    ZH[message] || PREFIXES.find { |prefix, _| message.start_with?(prefix) }&.last || message
  end
end

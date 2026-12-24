module ContentSafetyGate
  extend ActiveSupport::Concern

  private

  def safe_text_submission?(attrs, scene:, previous: nil)
    return true unless WechatContentSafety.enabled?

    text = attrs.to_h.slice("title", "content", "description", "name", "after_signup", "signup_message", "notes", "tags", "requirement_tags").values.compact.join("\n")
    WechatContentSafety.check!(content: text, scene: scene, identity: safety_identity)
    ContentImageReferences.check!(attrs, previous: previous, appid: safety_identity&.appid)
    true
  rescue WechatContentSafety::RejectedImage
    render_error("请重新上传图片，完成内容安全检测后再发布。")
    false
  rescue WechatContentSafety::Rejected
    render_error("发布内容含违规信息，请修改后重试。")
    false
  rescue WechatContentSafety::Unavailable
    render_error("内容安全检测暂不可用，请稍后重试。", status: :service_unavailable)
    false
  end
end

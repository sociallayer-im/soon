class AuthMailer < ApplicationMailer
  # The one-time sign-in / verification code. Sent synchronously by the caller
  # (deliver_now) so a delivery failure surfaces on the request that asked for it.
  def login_code(email:, code:)
    @code = code
    @expiry_minutes = (AuthCode::EXPIRY / 60).to_i
    # The code leads the subject so it can be read straight off the
    # notification, without opening the mail.
    mail(to: email, subject: "#{code} · Your #{BRAND_NAME} sign-in code")
  end
end

require "test_helper"

# Only the HTTP call to Google's tokeninfo endpoint is stubbed.
class GoogleAuthTest < ActiveSupport::TestCase
  CLIENT_ID = "sola-web.apps.googleusercontent.com".freeze

  def with_client_id(value = CLIENT_ID)
    previous = ENV["GOOGLE_CLIENT_ID"]
    ENV["GOOGLE_CLIENT_ID"] = value
    yield
  ensure
    ENV["GOOGLE_CLIENT_ID"] = previous
  end

  def info(overrides = {})
    { "aud" => CLIENT_ID, "azp" => CLIENT_ID, "email" => "Googler@Test.com",
      "email_verified" => "true", "exp" => (Time.now.to_i + 600).to_s }.merge(overrides)
  end

  def verify_with(token_info)
    GoogleAuth.stub(:fetch_token_info, token_info) { GoogleAuth.verified_email("ya29.token") }
  end

  test "returns the normalized email for a token issued to our client" do
    with_client_id { assert_equal "googler@test.com", verify_with(info) }
  end

  test "rejects a token issued to another site's Google client" do
    with_client_id do
      assert_nil verify_with(info("aud" => "evil.apps.googleusercontent.com", "azp" => "evil.apps.googleusercontent.com"))
    end
  end

  test "accepts any of several configured client ids" do
    with_client_id("other.apps.googleusercontent.com, #{CLIENT_ID}") do
      assert_equal "googler@test.com", verify_with(info)
    end
  end

  test "rejects everything when GOOGLE_CLIENT_ID is unset" do
    with_client_id(nil) { assert_nil verify_with(info) }
  end

  test "rejects unverified or missing email" do
    with_client_id do
      assert_nil verify_with(info("email_verified" => "false"))
      assert_nil verify_with(info.except("email_verified"))
      assert_nil verify_with(info("email" => ""))
    end
  end

  test "rejects an expired token and a token Google refuses" do
    with_client_id do
      assert_nil verify_with(info("exp" => (Time.now.to_i - 1).to_s))
      assert_nil verify_with(nil)
    end
  end

  test "rejects a blank token without calling Google" do
    with_client_id { assert_nil GoogleAuth.verified_email("") }
  end
end

require "test_helper"

class ApiRootTest < ActionDispatch::IntegrationTest
  test "opening the API host in a browser explains what it is" do
    get "/"
    assert_response :success
    assert_match "text/plain", response.content_type
    assert_includes response.body, "Surf API"
    assert_includes response.body, "https://web.soda.fan"
  end

  test "unknown paths still 404" do
    get "/no-such-page"
    assert_response :not_found
  end
end

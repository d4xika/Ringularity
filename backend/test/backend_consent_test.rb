ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"

class BackendConsentTest < ActionDispatch::IntegrationTest
  def receipt
    { consent: true, consent_version: BackendConsent::TEXT_VERSION, consent_at: 1.minute.ago.iso8601(6) }
  end

  test "three registrations store explicit versioned consent and server receipt time" do
    3.times do |i|
      consent = receipt
      post "/api/users/register", params: { email: "consent-#{i}@example.com", password: "password" }.merge(consent), as: :json
      assert_response :ok
      user = User.find(JSON.parse(response.body).fetch("user_id"))
      assert_in_delta Time.iso8601(consent[:consent_at]).to_f, user.consent_at.to_f, 0.001
      assert_equal BackendConsent::TEXT_VERSION, user.consent_version
      assert_in_delta Time.current.to_f, user.consent_recorded_at.to_f, 5
    end
  end

  test "invalid consent cannot create accounts" do
    [{}, receipt.merge(consent: false), receipt.merge(consent: "true"), receipt.merge(consent_version: "old"), receipt.except(:consent_at), receipt.merge(consent_at: "bad"), receipt.merge(consent_at: 1.day.from_now.iso8601)].each do |consent|
      assert_no_difference "User.count" do
        post "/api/users/register", params: { email: "invalid@example.com", password: "password" }.merge(consent), as: :json
        assert_response :unprocessable_entity
      end
    end
  end

  test "existing accounts acquire a receipt only after authenticated explicit consent" do
    user = User.create!(email: "existing@example.com", password: "password", auth_key: "old-key")
    post "/api/users/login", params: { email: user.email, password: "password" }, as: :json
    assert_response :unprocessable_entity
    assert_nil user.reload.consent_at
    assert_equal "old-key", user.auth_key

    post "/api/users/login", params: { email: user.email, password: "wrong" }.merge(receipt), as: :json
    assert_response :unauthorized
    assert_nil user.reload.consent_at

    post "/api/users/login", params: { email: user.email, password: "password" }.merge(receipt), as: :json
    assert_response :ok
    assert_equal BackendConsent::TEXT_VERSION, user.reload.consent_version
  end

  test "authorization records renewals but cannot roll back a newer receipt" do
    user = User.create!(email: "authorize@example.com", password: "password", auth_key: "old-key")
    consent = receipt
    post "/api/users/authorize", params: { user_id: user.id, auth_key: user.auth_key }.merge(consent), as: :json
    assert_response :ok
    user.reload
    original = user.attributes.slice("consent_at", "consent_version", "consent_recorded_at")
    [consent, consent.merge(consent_at: 1.day.ago.iso8601)].each do |item|
      post "/api/users/authorize", params: { user_id: user.id, auth_key: user.auth_key }.merge(item), as: :json
      assert_response :ok
      assert_equal original, user.reload.attributes.slice(*original.keys)
    end
    post "/api/users/authorize", params: { user_id: user.id, auth_key: user.auth_key }.merge(consent.merge(consent_at: Time.current.iso8601(6))), as: :json
    assert_response :ok
    assert_operator user.reload.consent_at, :>, original["consent_at"]
    get "/api/users/export_data", headers: { "X-User-Id" => user.id.to_s, "X-Auth-Key" => user.auth_key }
    assert_response :ok
    assert_equal BackendConsent::TEXT_VERSION, JSON.parse(response.body).dig("consent", "text_version")
  end
end

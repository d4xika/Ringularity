class BackendConsent
  TEXT_VERSION = "2026-12-08.1".freeze

  class Invalid < StandardError; end

  def self.attributes(params)
    unless params[:consent] == true && params[:consent_version] == TEXT_VERSION
      raise Invalid, "Explicit consent to the current privacy text is required"
    end

    accepted_at = Time.iso8601(params[:consent_at].to_s)
    if accepted_at > Time.current + 5.minutes
      raise Invalid, "Consent time cannot be in the future"
    end

    { consent_at: accepted_at, consent_version: TEXT_VERSION, consent_recorded_at: Time.current }
  rescue ArgumentError
    raise Invalid, "A valid consent timestamp is required"
  end
end

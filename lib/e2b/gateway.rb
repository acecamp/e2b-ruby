# frozen_string_literal: true

require "uri"

module E2B
  # Routes E2B API calls and sandbox ports through one HTTPS origin.
  class Gateway
    attr_reader :url, :authority

    def self.from_url(value)
      new(value) unless value.nil? || value == ""
    end

    def initialize(value)
      uri = URI.parse(value)
      unless uri.is_a?(URI::HTTPS) && uri.host && uri.port.between?(1, 65_535) &&
             !uri.userinfo && !uri.query && !uri.fragment && ["", "/"].include?(uri.path)
        raise ConfigurationError, "E2B gateway URL must be an HTTPS origin, for example https://gateway.example.com"
      end

      @authority = (uri.port == 443 ? uri.host : "#{uri.host}:#{uri.port}").freeze
      @url = "https://#{@authority}".freeze
    rescue URI::InvalidURIError
      raise ConfigurationError, "Invalid E2B gateway URL"
    end

    def sandbox_url(id, port)
      raise ArgumentError, "Invalid gateway sandbox ID" unless /\A[a-z0-9][a-z0-9_-]*\z/i.match?(id.to_s)

      valid_port = /\A[1-9]\d{0,4}\z/.match?(port.to_s) && port.to_i <= 65_535
      raise ArgumentError, "Invalid gateway sandbox port" unless valid_port

      "#{url}/_e2b/sandboxes/#{id}/ports/#{port}"
    end
  end
end

# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe E2B do
  let(:gateway) { "https://gateway.example.test" }
  let(:ports) { "#{gateway}/_e2b/sandboxes/sbx_123/ports" }
  let(:details) do
    { sandboxID: "sbx_123", domain: "provider.example.test", envdAccessToken: "envd-token" }
  end

  def create_sandbox
    stub_request(:post, "#{gateway}/sandboxes").with(headers: { "X-API-Key" => "management-key" })
                                               .to_return(body: details.to_json)
    E2B::Sandbox.create(api_key: "management-key")
  end

  context "with a gateway in the application configuration" do
    before { described_class.configure { |config| config.gateway_url = gateway } }

    it "routes both unary and streaming Start requests through the gateway after sandbox creation" do
      sandbox = create_sandbox
      data = { "event" => { "Data" => { "stdout" => Base64.strict_encode64("hello") } } }
      final = { "event" => { "End" => { "exitCode" => 0 } } }
      frames = [data, final].map(&:to_json).map { |json| [0, json.bytesize].pack("CN") + json }.join
      start = stub_request(:post, "#{ports}/49983/process.Process/Start")
              .with(headers: { "X-Access-Token" => "envd-token" })
              .to_return(body: frames)

      expect(sandbox.commands.run("echo hello").stdout).to eq("hello")
      output = []
      sandbox.commands.run("echo hello", on_stdout: ->(text) { output << text })
      expect(output).to eq(["hello"])
      expect(start).to have_been_requested.twice
    end

    it "routes file transfers on a reconnected sandbox with its access token and encoded path" do
      stub_request(:post, "#{gateway}/sandboxes/sbx_123/connect").to_return(body: details.to_json)
      sandbox = E2B::Sandbox.connect("sbx_123", api_key: "management-key")
      request_params = { query: { "path" => "/tmp/a + b" }, headers: { "X-Access-Token" => "envd-token" } }
      stub_request(:get, "#{ports}/49983/files").with(request_params).to_return(body: "hello")
      upload = stub_request(:post, "#{ports}/49983/files").with(request_params).to_return(body: "[]")

      expect(sandbox.files.read("/tmp/a + b")).to eq("hello")
      sandbox.files.write("/tmp/a + b", "test")
      expect(upload).to have_been_requested.once
    end

    it "generates addressable port, MCP and signed file links with the same authority" do
      sandbox = create_sandbox
      allow(Time).to receive(:now).and_return(Time.at(1_700_000_000))

      expect(sandbox.get_host(8080)).to eq("gateway.example.test")
      expect(sandbox.get_url(8080)).to eq("#{ports}/8080/")
      expect(sandbox.get_mcp_url).to eq("#{ports}/50005/mcp")
      query = "path=%2Ftmp%2Fmy+file.txt&username=dev+user"
      download = sandbox.download_url("/tmp/my file.txt", user: "dev user", use_signature_expiration: 60)
      upload = sandbox.upload_url("/tmp/my file.txt", user: "dev user", use_signature_expiration: 60)
      expect(download).to eq("#{ports}/49983/files?#{query}&signature=v1_mhCcPjgi%2BL9J%2F0NjgKNfvmhRNfUNJIReQ9F4SnmGj3Q&signature_expiration=1700000060")
      expect(upload).to eq("#{ports}/49983/files?#{query}&signature=v1_a%2FxNf3cifN6uo%2FKzZth1RPnUHdo%2BkpEzkenZ%2BzC8Uzo&signature_expiration=1700000060")
    end

    it "requests a template upload link through the gateway and sends the archive directly to its signed URL" do
      storage_path = "/test-bucket/a%2Fb//layer.tar?part=1&part=2&name=a%20b&Signature=a%2Bb%2Fc%3D"
      storage_url = "https://objects.example.test:8443#{storage_path}"
      signed_headers = { "x-upload-mode" => "block", "content-type" => "application/gzip" }
      raw_targets = []
      # WebMock normalizes the query before matching requests; capture the wire target first.
      allow_any_instance_of(Net::HTTP).to receive(:request).and_wrap_original do |original, req, *args, &block|
        raw_targets << req.path if req.method == "PUT"
        original.call(req, *args, &block)
      end
      stub_request(:post, "#{gateway}/v3/templates").to_return(body: { templateID: "tpl", buildID: "bld" }.to_json)
      lookup = %r{\A#{Regexp.escape(gateway)}/templates/tpl/files/[^/]+\z}
      stub_request(:get, lookup).with(headers: { "X-API-Key" => "management-key", "Authorization" => "Bearer build-token" })
                                .to_return(body: { present: false, url: storage_url, headers: signed_headers }.to_json)
      upload = stub_request(:put, storage_url).with(headers: signed_headers) do |req|
        req.body.b.start_with?("\x1F\x8B".b) &&
          req.headers.keys.none? { |k| %w[x-api-key x-access-token authorization cookie].include?(k.downcase) }
      end
      stub_request(:post, "#{gateway}/v2/templates/tpl/builds/bld").to_return(status: 200)

      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "app.rb"), "puts 'hello'")
        template = E2B::Template.new(file_context_path: dir).from_base_image.copy("app.rb", "/app/")
        E2B::Template.build_in_background(template, name: "gateway-test", api_key: "management-key", access_token: "build-token")
      end
      expect(upload).to have_been_requested.once
      expect(raw_targets).to eq([storage_path])
    end
  end

  it "connects to an IPv6 gateway for unary RPCs and files" do
    origin = "https://[::1]:8443"
    described_class.configure { |config| config.gateway_url = origin }
    stub_request(:post, "#{origin}/sandboxes").to_return(body: details.to_json)
    sandbox = E2B::Sandbox.create(api_key: "test-key")
    envd = "#{origin}/_e2b/sandboxes/sbx_123/ports/49983"
    stub_request(:post, "#{envd}/process.Process/List").to_return(body: { processes: [] }.to_json)
    stub_request(:get, "#{envd}/files").with(query: { path: "/hello" }).to_return(body: "hello")
    # The URI authority keeps its brackets. The address used to open the socket cannot include them.
    expect(Net::HTTP).to receive(:new).with("::1", 8443, any_args).twice.and_call_original

    expect(sandbox.commands.list).to eq([])
    expect(sandbox.files.read("/hello")).to eq("hello")
  end

  it "uses the HTTPS proxy for gateway file transfers" do
    origin = "https://192.0.2.1"
    described_class.configure { |config| config.gateway_url = origin }
    stub_request(:post, "#{origin}/sandboxes").to_return(body: details.to_json)
    sandbox = E2B::Sandbox.create(api_key: "test-key")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("https_proxy").and_return("http://192.0.2.10:3128")
    allow(ENV).to receive(:[]).with("no_proxy").and_return("")
    file_url = "#{origin}/_e2b/sandboxes/sbx_123/ports/49983/files"
    stub_request(:get, file_url).with(query: { path: "/hello" }).to_return(body: "hello")
    stub_request(:post, file_url).with(query: { path: "/hello" }).to_return(body: "[]")
    expect(Net::HTTP).to receive(:new).with("192.0.2.1", 443, "192.0.2.10", 3128, nil, nil).twice.and_call_original

    expect(sandbox.files.read("/hello")).to eq("hello")
    sandbox.files.write("/hello", "updated")
  end

  it "uses the legacy client's gateway for snapshots and sandbox links even if the global gateway changes" do
    client = E2B::Client.new(api_key: "management-key", gateway_url: gateway)
    stub_request(:get, "#{gateway}/sandboxes/sbx_123").to_return(body: details.to_json)
    sandbox = client.get("sbx_123")
    described_class.configure { |config| config.gateway_url = "https://other.example.test" }
    stub_request(:get, "#{gateway}/snapshots")
      .with(query: { "limit" => "100", "sandboxID" => "sbx_123" }).to_return(body: "[]")

    expect(sandbox.list_snapshots.next_items).to eq([])
    expect(sandbox.get_url(8080)).to eq("#{ports}/8080/")
  end

  it "honors a globally configured gateway for a legacy client created with its own API key" do
    described_class.configure { |config| config.gateway_url = "#{gateway}/" }
    stub_request(:get, "#{gateway}/sandboxes/sbx_123")
      .with(headers: { "X-API-Key" => "client-key" }).to_return(body: details.to_json)

    sandbox = E2B::Client.new(api_key: "client-key").get("sbx_123")

    expect(sandbox.get_url(8080)).to eq("#{ports}/8080/")
  end

  it "rejects gateway settings that include credentials, paths, or plaintext transport" do
    ["https://user@gateway.example.test", "#{gateway}/extra", "http://gateway.example.test"].each do |url|
      expect { E2B::Configuration.new(gateway_url: url) }.to raise_error(E2B::ConfigurationError)
    end
  end
end

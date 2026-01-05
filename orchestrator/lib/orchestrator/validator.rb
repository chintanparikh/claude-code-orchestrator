# frozen_string_literal: true

require "net/http"
require "uri"

module Orchestrator
  class Validator
    attr_reader :logger, :config, :base_url

    def initialize(base_url: "http://localhost:3000")
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @base_url = base_url
    end

    # Run all validation checks
    def run_all
      logger.banner("INTEGRATION VALIDATIONS")

      failures = 0

      failures += 1 unless integration_smoke_test
      failures += 1 unless validate_graphql_contracts
      verify_component_wiring # Warnings only, doesn't fail

      if failures.positive?
        logger.error("Validation checks found #{failures} critical issue(s)")
        false
      else
        logger.ok("All validation checks passed")
        true
      end
    end

    # Test that the server actually boots and responds
    def integration_smoke_test
      logger.info("Running integration smoke test...")

      failures = 0

      # 1. Check server responds
      logger.info("Checking server responds to requests...")
      begin
        response = http_get("/")
        if response.is_a?(Net::HTTPSuccess) || response.is_a?(Net::HTTPRedirection)
          logger.ok("Server responding (HTTP #{response.code})")
        else
          logger.error("Server returned HTTP #{response.code}")
          failures += 1
        end
      rescue StandardError => e
        logger.error("Server not responding: #{e.message}")
        failures += 1
      end

      # 2. Check GraphQL endpoint
      logger.info("Checking GraphQL endpoint...")
      begin
        gql_response = graphql_query("{ __schema { queryType { name } } }")

        if gql_response["errors"]
          error_msg = gql_response.dig("errors", 0, "message")
          if error_msg == "Unauthorized"
            logger.ok("GraphQL endpoint working (auth required)")
          else
            logger.error("GraphQL error: #{error_msg}")
            failures += 1
          end
        else
          logger.ok("GraphQL endpoint healthy")
        end
      rescue StandardError => e
        logger.error("GraphQL check failed: #{e.message}")
        failures += 1
      end

      # 3. Check JavaScript bundles
      logger.info("Checking JavaScript bundles...")
      begin
        response = http_get("/")
        if response.body.include?(".js")
          logger.ok("JavaScript bundles referenced in HTML")
        else
          logger.warn("No JavaScript bundles found in HTML")
        end
      rescue StandardError
        logger.warn("Could not verify JavaScript bundles")
      end

      failures.zero?
    end

    # Validate frontend GraphQL queries match backend schema
    def validate_graphql_contracts
      logger.info("Validating GraphQL contracts...")

      failures = 0

      # Find frontend GraphQL operations
      frontend_queries = scan_frontend_graphql_queries
      if frontend_queries.empty?
        logger.info("No GraphQL operations found in frontend")
        return true
      end

      logger.info("Found frontend operations: #{frontend_queries.join(", ")}")

      # Get backend schema
      begin
        schema = fetch_graphql_schema
        backend_queries = schema.dig("data", "__schema", "queryType", "fields")&.map { |f| f["name"] } || []
        backend_mutations = schema.dig("data", "__schema", "mutationType", "fields")&.map { |f| f["name"] } || []
        all_backend_ops = backend_queries + backend_mutations

        logger.info("Backend provides: #{all_backend_ops.join(", ")}")

        # Check for mismatches
        frontend_queries.each do |query|
          next if all_backend_ops.any? { |op| op.downcase == query.downcase }

          logger.error("Frontend uses '#{query}' but backend doesn't have it")
          failures += 1
        end
      rescue StandardError => e
        logger.warn("Could not validate GraphQL contracts: #{e.message}")
        return true
      end

      if failures.zero?
        logger.ok("All frontend GraphQL operations have matching backend resolvers")
      else
        logger.error("Found #{failures} GraphQL contract violation(s)")
      end

      failures.zero?
    end

    # Check that components are wired into the application
    def verify_component_wiring
      logger.info("Verifying component wiring...")

      warnings = 0

      # Check route files are wired
      routes_file = File.join(@config.workspace, "app/javascript/routes/Routes.tsx")
      if File.exist?(routes_file)
        routes_content = File.read(routes_file)

        Dir.glob(File.join(@config.workspace, "app/javascript/routes/*.tsx")).each do |file|
          next if file.end_with?("Routes.tsx")

          basename = File.basename(file, ".tsx")
          unless routes_content.include?(basename)
            logger.warn("Route '#{basename}' exists but may not be wired into Routes.tsx")
            warnings += 1
          end
        end
      end

      # Check section components are imported
      sections_dir = File.join(@config.workspace, "app/javascript/components/sections")
      if File.directory?(sections_dir)
        Dir.glob(File.join(sections_dir, "*.tsx")).each do |file|
          basename = File.basename(file, ".tsx")
          import_count = count_imports(basename)

          if import_count.zero?
            logger.warn("Section '#{basename}' is defined but never imported")
            warnings += 1
          end
        end
      end

      if warnings.zero?
        logger.ok("All components appear to be properly wired")
      else
        logger.warn("Found #{warnings} potential wiring issue(s)")
      end

      true # Don't fail on warnings
    end

    private

    def http_get(path)
      uri = URI.parse("#{@base_url}#{path}")
      http = Net::HTTP.new(uri.host, uri.port)
      http.open_timeout = 5
      http.read_timeout = 10

      request = Net::HTTP::Get.new(uri.request_uri)
      http.request(request)
    end

    def graphql_query(query)
      uri = URI.parse("#{@base_url}/graphql")
      http = Net::HTTP.new(uri.host, uri.port)
      http.open_timeout = 5
      http.read_timeout = 10

      request = Net::HTTP::Post.new(uri.request_uri)
      request["Content-Type"] = "application/json"
      request.body = { query: query }.to_json

      response = http.request(request)
      JSON.parse(response.body)
    end

    def fetch_graphql_schema
      graphql_query("{ __schema { queryType { fields { name } } mutationType { fields { name } } } }")
    end

    def scan_frontend_graphql_queries
      queries = []

      Dir.glob(File.join(@config.workspace, "app/javascript/**/*.{ts,tsx}")).each do |file|
        content = File.read(file)

        # Find gql`` template literals and extract query names
        content.scan(/gql`[^`]*?(query|mutation)\s+(\w+)/m) do |_, name|
          queries << name
        end

        # Find query field usages like borrower(id: or loanApplication(id:
        content.scan(/\b(borrower|user|loan|property|income|asset)\s*\(/i) do |name|
          queries << name.first
        end
      end

      queries.uniq
    end

    def count_imports(component_name)
      count = 0

      Dir.glob(File.join(@config.workspace, "app/javascript/**/*.{ts,tsx}")).each do |file|
        content = File.read(file)
        count += 1 if content.include?("import") && content.include?(component_name)
      end

      count
    end
  end
end

# frozen_string_literal: true

require "json"
require "open3"
require "set"
require "digest"

module Orchestrator
  # Regression-aware QA runner for incremental mode
  # Runs targeted tests based on file changes and integration points
  class RegressionQA
    MAX_FIX_ITERATIONS = 3

    attr_reader :workspace, :logger, :config, :claude, :changesets

    # Test run modes
    MODES = %i[targeted full regression_only feature_only].freeze

    def initialize(workspace: nil, changesets: [])
      @workspace = workspace || Orchestrator.config.workspace
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @claude = Claude.new(timeout: 300)
      @changesets = changesets
      @test_file_cache = {}
      @file_to_tests_cache = {}
    end

    # Run QA with regression awareness
    # @param mode [Symbol] :targeted (default), :full, :regression_only, :feature_only
    # @param features [Array<IncrementalFeature>] features being implemented
    def run(mode: :targeted, features: [])
      logger.banner("REGRESSION-AWARE QA (#{mode})")

      case mode
      when :targeted
        run_targeted_qa(features)
      when :full
        run_full_qa
      when :regression_only
        run_regression_tests
      when :feature_only
        run_feature_tests(features)
      else
        raise ArgumentError, "Unknown QA mode: #{mode}"
      end
    end

    # Main targeted QA: run affected tests + feature tests
    def run_targeted_qa(features)
      results = {
        regression: { success: true, run: false, failures: [] },
        feature: { success: true, run: false, failures: [] },
        overall: true
      }

      # 1. Identify affected existing tests based on changesets
      affected_tests = identify_affected_tests
      logger.info("Found #{affected_tests.count} affected test files")

      # 2. Run regression tests for affected files
      if affected_tests.any?
        results[:regression] = run_test_subset(
          affected_tests,
          category: "Regression",
          fix_on_failure: true
        )
        results[:regression][:run] = true
      else
        logger.detail("No existing tests affected by changes")
      end

      # 3. Run feature-specific QA
      if features.any?
        results[:feature] = run_feature_qa(features)
        results[:feature][:run] = true
      end

      # Determine overall result
      results[:overall] = results[:regression][:success] && results[:feature][:success]

      # Log summary
      log_qa_summary(results)

      results[:overall]
    end

    # Identify tests affected by file changes
    def identify_affected_tests
      affected = Set.new

      # Build test dependency map if needed
      build_test_dependency_map if @file_to_tests_cache.empty?

      # Check each changeset
      @changesets.each do |changeset|
        file_path = changeset.file_path

        # Direct test associations
        if @file_to_tests_cache[file_path]
          affected.merge(@file_to_tests_cache[file_path])
        end

        # Pattern-based associations
        associated_tests = find_tests_by_pattern(file_path)
        affected.merge(associated_tests)

        # Integration point tests
        integration_tests = find_integration_tests(file_path)
        affected.merge(integration_tests)
      end

      affected.to_a
    end

    # Build a map of source files to their test files
    def build_test_dependency_map
      logger.detail("Building test dependency map...")

      # Find all test files
      test_patterns = %w[
        spec/**/*_spec.rb
        test/**/*_test.rb
        spec/**/*_spec.ts
        spec/**/*_spec.tsx
        __tests__/**/*.test.ts
        __tests__/**/*.test.tsx
        **/*.spec.ts
        **/*.spec.tsx
        **/*.test.ts
        **/*.test.tsx
      ]

      test_patterns.each do |pattern|
        Dir.glob(File.join(@workspace, pattern)).each do |test_file|
          relative_test = test_file.sub("#{@workspace}/", "")
          analyze_test_dependencies(relative_test)
        end
      end
    end

    # Analyze a test file to find its source dependencies
    def analyze_test_dependencies(test_file)
      full_path = File.join(@workspace, test_file)
      return unless File.exist?(full_path)

      content = File.read(full_path)
      @test_file_cache[test_file] = Digest::MD5.hexdigest(content)

      # Extract require/import statements
      source_files = extract_dependencies(content, test_file)

      source_files.each do |source_file|
        @file_to_tests_cache[source_file] ||= Set.new
        @file_to_tests_cache[source_file].add(test_file)
      end
    end

    # Extract source file dependencies from test content
    def extract_dependencies(content, test_file)
      dependencies = Set.new

      # Ruby require/require_relative patterns
      content.scan(/require[_relative]*\s+['"]([^'"]+)['"]/) do |path|
        resolved = resolve_ruby_path(path.first, test_file)
        dependencies.add(resolved) if resolved
      end

      # TypeScript/JavaScript import patterns
      content.scan(/import\s+.*?from\s+['"]([^'"]+)['"]/) do |path|
        resolved = resolve_js_path(path.first, test_file)
        dependencies.add(resolved) if resolved
      end

      content.scan(/require\(['"]([^'"]+)['"]\)/) do |path|
        resolved = resolve_js_path(path.first, test_file)
        dependencies.add(resolved) if resolved
      end

      # Described class pattern (RSpec)
      content.scan(/describe\s+(\w+(?:::\w+)*)/) do |class_name|
        # Convert class name to file path (e.g., User::Profile -> app/models/user/profile.rb)
        resolved = class_name_to_file(class_name.first)
        dependencies.add(resolved) if resolved
      end

      dependencies
    end

    # Find tests by file pattern matching
    def find_tests_by_pattern(file_path)
      tests = Set.new

      # Extract base name and type
      basename = File.basename(file_path, ".*")
      ext = File.extname(file_path)
      dirname = File.dirname(file_path)

      # Common test file patterns
      test_patterns = case ext
                      when ".rb"
                        [
                          "spec/**/#{basename}_spec.rb",
                          "spec/**/#{dirname.split("/").last}/#{basename}_spec.rb",
                          "test/**/#{basename}_test.rb"
                        ]
                      when ".tsx", ".ts", ".jsx", ".js"
                        [
                          "**/__tests__/#{basename}.test{.ts,.tsx,.js,.jsx}",
                          "**/#{basename}.spec{.ts,.tsx,.js,.jsx}",
                          "**/#{basename}.test{.ts,.tsx,.js,.jsx}"
                        ]
                      else
                        []
                      end

      test_patterns.each do |pattern|
        Dir.glob(File.join(@workspace, pattern)).each do |test_file|
          tests.add(test_file.sub("#{@workspace}/", ""))
        end
      end

      tests
    end

    # Find integration tests that might be affected
    def find_integration_tests(file_path)
      tests = Set.new

      # Identify integration test locations based on file type
      integration_patterns = case file_path
                             when %r{app/models/}
                               %w[
                                 spec/integration/**/*_spec.rb
                                 spec/features/**/*_spec.rb
                                 spec/system/**/*_spec.rb
                               ]
                             when %r{app/controllers/}, %r{app/graphql/}
                               %w[
                                 spec/requests/**/*_spec.rb
                                 spec/integration/**/*_spec.rb
                                 spec/features/**/*_spec.rb
                               ]
                             when %r{app/javascript/}, %r{app/frontend/}
                               %w[
                                 **/*.e2e.spec.ts
                                 **/*.e2e.spec.tsx
                                 **/e2e/**/*.spec.ts
                                 spec/system/**/*_spec.rb
                               ]
                             else
                               []
                             end

      # Extract keywords from file path for filtering
      keywords = extract_keywords(file_path)

      integration_patterns.each do |pattern|
        Dir.glob(File.join(@workspace, pattern)).each do |test_file|
          relative = test_file.sub("#{@workspace}/", "")
          # Only include if test file contains relevant keywords
          test_content = File.read(test_file)
          if keywords.any? { |kw| test_content.downcase.include?(kw) }
            tests.add(relative)
          end
        end
      end

      tests
    end

    # Run a subset of tests with optional fix loop
    def run_test_subset(test_files, category:, fix_on_failure: false)
      result = {
        success: true,
        total: test_files.count,
        passed: 0,
        failures: []
      }

      return result if test_files.empty?

      logger.info("Running #{category} tests (#{test_files.count} files)...")

      iteration = 0

      loop do
        iteration += 1
        run_result = execute_tests(test_files)

        result[:passed] = run_result[:passed]
        result[:failures] = run_result[:failures]

        if run_result[:success]
          result[:success] = true
          logger.ok("#{category} tests passed!")
          break
        end

        logger.warn("#{category} tests failed: #{run_result[:failures].count} failures")

        if !fix_on_failure || iteration >= MAX_FIX_ITERATIONS
          result[:success] = false
          break
        end

        # Attempt to fix failures
        logger.info("Attempting to fix #{category} failures (iteration #{iteration})...")
        fix_test_failures(run_result[:failures])
      end

      result
    end

    # Execute test files
    def execute_tests(test_files)
      result = {
        success: true,
        total: 0,
        passed: 0,
        failures: []
      }

      # Group by test type
      ruby_tests = test_files.select { |f| f.end_with?(".rb") }
      js_tests = test_files.reject { |f| f.end_with?(".rb") }

      # Run Ruby tests (RSpec/Minitest)
      if ruby_tests.any?
        ruby_result = run_ruby_tests(ruby_tests)
        result[:total] += ruby_result[:total]
        result[:passed] += ruby_result[:passed]
        result[:failures].concat(ruby_result[:failures])
        result[:success] &&= ruby_result[:success]
      end

      # Run JS/TS tests (Jest/Playwright)
      if js_tests.any?
        js_result = run_js_tests(js_tests)
        result[:total] += js_result[:total]
        result[:passed] += js_result[:passed]
        result[:failures].concat(js_result[:failures])
        result[:success] &&= js_result[:success]
      end

      result
    end

    # Run Ruby tests
    def run_ruby_tests(test_files)
      logger.detail("Running #{test_files.count} Ruby test files...")

      cmd = if test_files.any? { |f| f.include?("spec/") }
              "bundle exec rspec #{test_files.join(" ")} --format json"
            else
              "bundle exec rails test #{test_files.join(" ")}"
            end

      Bundler.with_unbundled_env do
        stdout, stderr, status = Open3.capture3(cmd, chdir: @workspace)
        parse_ruby_test_output(stdout, stderr, status)
      end
    end

    # Parse RSpec JSON output
    def parse_ruby_test_output(stdout, stderr, status)
      result = { success: status.success?, total: 0, passed: 0, failures: [] }

      begin
        json = JSON.parse(stdout)
        result[:total] = json["summary"]["example_count"] || 0
        result[:passed] = result[:total] - (json["summary"]["failure_count"] || 0)

        json["examples"]&.each do |example|
          next unless example["status"] == "failed"

          result[:failures] << {
            name: example["full_description"],
            file: example["file_path"],
            line: example["line_number"],
            error: example.dig("exception", "message"),
            backtrace: example.dig("exception", "backtrace")&.first(5)
          }
        end
      rescue JSON::ParserError
        # Fall back to basic parsing
        result[:total] = 1
        result[:passed] = status.success? ? 1 : 0
        result[:failures] << { error: stderr } unless status.success?
      end

      result
    end

    # Run JavaScript/TypeScript tests
    def run_js_tests(test_files)
      logger.detail("Running #{test_files.count} JS test files...")

      # Determine test runner based on config files
      runner = detect_js_test_runner

      case runner
      when :jest
        run_jest_tests(test_files)
      when :playwright
        run_playwright_tests(test_files)
      when :vitest
        run_vitest_tests(test_files)
      else
        logger.warn("No JS test runner detected, skipping JS tests")
        { success: true, total: 0, passed: 0, failures: [] }
      end
    end

    # Detect which JS test runner to use
    def detect_js_test_runner
      if File.exist?(File.join(@workspace, "playwright.config.ts")) ||
         File.exist?(File.join(@workspace, "playwright.config.js"))
        :playwright
      elsif File.exist?(File.join(@workspace, "jest.config.js")) ||
            File.exist?(File.join(@workspace, "jest.config.ts"))
        :jest
      elsif File.exist?(File.join(@workspace, "vitest.config.ts")) ||
            File.exist?(File.join(@workspace, "vitest.config.js"))
        :vitest
      end
    end

    # Run Jest tests
    def run_jest_tests(test_files)
      cmd = "npx jest #{test_files.join(" ")} --json"
      stdout, stderr, status = Open3.capture3(cmd, chdir: @workspace)

      result = { success: status.success?, total: 0, passed: 0, failures: [] }

      begin
        json = JSON.parse(stdout)
        result[:total] = json["numTotalTests"] || 0
        result[:passed] = json["numPassedTests"] || 0

        json["testResults"]&.each do |test_result|
          test_result["assertionResults"]&.each do |assertion|
            next unless assertion["status"] == "failed"

            result[:failures] << {
              name: assertion["fullName"],
              file: test_result["name"],
              error: assertion["failureMessages"]&.join("\n")
            }
          end
        end
      rescue JSON::ParserError
        result[:failures] << { error: stderr } unless status.success?
      end

      result
    end

    # Run Playwright tests
    def run_playwright_tests(test_files)
      cmd = "npx playwright test #{test_files.join(" ")} --reporter=json"
      stdout, stderr, status = Open3.capture3(cmd, chdir: @workspace)

      result = { success: status.success?, total: 0, passed: 0, failures: [] }

      begin
        json = JSON.parse(stdout)
        stats = json["stats"] || {}
        result[:total] = stats["expected"] || 0
        result[:passed] = stats["passed"] || 0

        json["suites"]&.each do |suite|
          extract_playwright_failures(suite, result[:failures])
        end
      rescue JSON::ParserError
        result[:failures] << { error: stderr } unless status.success?
      end

      result
    end

    # Run Vitest tests
    def run_vitest_tests(test_files)
      cmd = "npx vitest run #{test_files.join(" ")} --reporter=json"
      stdout, stderr, status = Open3.capture3(cmd, chdir: @workspace)

      result = { success: status.success?, total: 0, passed: 0, failures: [] }

      begin
        json = JSON.parse(stdout)
        result[:total] = json["numTotalTests"] || 0
        result[:passed] = json["numPassedTests"] || 0

        json["testResults"]&.each do |test_result|
          test_result["assertionResults"]&.each do |assertion|
            next unless assertion["status"] == "failed"

            result[:failures] << {
              name: assertion["fullName"],
              file: test_result["name"],
              error: assertion["failureMessages"]&.join("\n")
            }
          end
        end
      rescue JSON::ParserError
        result[:failures] << { error: stderr } unless status.success?
      end

      result
    end

    # Run feature-specific QA
    def run_feature_qa(features)
      result = { success: true, total: 0, passed: 0, failures: [] }

      features.each do |feature|
        logger.info("Running QA for feature: #{feature.name}")

        # Convert to hash format expected by FeatureQA
        feature_hash = feature.to_h.transform_keys(&:to_s)
        qa = FeatureQA.new(feature: feature_hash)

        if qa.run
          result[:passed] += 1
        else
          result[:success] = false
          result[:failures] << {
            name: feature.name,
            type: :feature,
            error: "Feature QA failed"
          }
        end
        result[:total] += 1
      end

      result
    end

    # Run full test suite (regression + integration)
    def run_full_qa
      logger.info("Running full test suite...")

      # Find all test files
      all_tests = find_all_tests
      run_test_subset(all_tests, category: "Full Suite", fix_on_failure: true)[:success]
    end

    # Run regression tests only
    def run_regression_tests
      affected = identify_affected_tests
      return true if affected.empty?

      run_test_subset(affected, category: "Regression", fix_on_failure: true)[:success]
    end

    # Run feature tests only
    def run_feature_tests(features)
      run_feature_qa(features)[:success]
    end

    private

    def find_all_tests
      test_patterns = %w[
        spec/**/*_spec.rb
        test/**/*_test.rb
        **/*.spec.ts
        **/*.spec.tsx
        **/*.test.ts
        **/*.test.tsx
      ]

      tests = []
      test_patterns.each do |pattern|
        Dir.glob(File.join(@workspace, pattern)).each do |f|
          tests << f.sub("#{@workspace}/", "")
        end
      end
      tests
    end

    def extract_playwright_failures(suite, failures)
      suite["specs"]&.each do |spec|
        spec["tests"]&.each do |test|
          next if %w[expected passed skipped].include?(test["status"])

          failures << {
            name: "#{suite["title"]} > #{spec["title"]}",
            file: spec["file"],
            line: spec["line"],
            error: test.dig("results", 0, "error", "message")
          }
        end
      end

      suite["suites"]&.each { |s| extract_playwright_failures(s, failures) }
    end

    def fix_test_failures(failures)
      return if failures.empty?

      failures.each do |failure|
        context = gather_failure_context(failure)

        prompt = <<~PROMPT
          A test has failed during regression testing. Analyze and fix.

          TEST FAILURE:
          Name: #{failure[:name]}
          File: #{failure[:file]}#{":#{failure[:line]}" if failure[:line]}
          Error: #{failure[:error]}

          #{context}

          CHANGED FILES (context):
          #{changesets.map { |c| "- #{c.operation}: #{c.file_path}" }.join("\n")}

          Determine if this is:
          1. A regression caused by our changes - fix the application code
          2. A flaky/outdated test - fix the test

          Provide minimal fixes as file blocks:
          ```filepath:/path/to/file
          content
          ```
        PROMPT

        response = @claude.call(prompt)
        apply_fixes(response)
      end
    end

    def gather_failure_context(failure)
      parts = []

      if failure[:file]
        full_path = File.join(@workspace, failure[:file])
        if File.exist?(full_path)
          parts << "TEST FILE:\n#{File.read(full_path)}"
        end
      end

      # Add related source files from changesets
      related = @changesets.select do |cs|
        failure[:file]&.include?(extract_base_name(cs.file_path)) ||
          failure[:name]&.downcase&.include?(extract_base_name(cs.file_path).downcase)
      end

      related.each do |cs|
        full_path = File.join(@workspace, cs.file_path)
        if File.exist?(full_path)
          parts << "CHANGED FILE (#{cs.file_path}):\n#{File.read(full_path)}"
        end
      end

      parts.join("\n\n---\n\n")
    end

    def apply_fixes(response)
      response.scan(/```(?:filepath:|[\w]+\s+filename=)([^\n]+)\n(.*?)```/m) do |path, content|
        clean_path = path.strip.sub(%r{^/}, "")
        full_path = File.join(@workspace, clean_path)

        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, content.strip)

        logger.file("Fixed: #{clean_path}")
      end
    end

    def resolve_ruby_path(path, from_file)
      # Simple resolution - could be enhanced
      "#{path.gsub("::", "/")}.rb" unless path.start_with?(".")
    end

    def resolve_js_path(path, from_file)
      return nil if path.start_with?("@") || !path.start_with?(".")

      base_dir = File.dirname(from_file)
      resolved = File.join(base_dir, path)
      resolved = "#{resolved}.ts" unless resolved.include?(".")
      resolved
    end

    def class_name_to_file(class_name)
      # Convert Ruby class name to file path
      # User::Profile -> app/models/user/profile.rb
      path = class_name.gsub("::", "/").gsub(/([a-z])([A-Z])/, '\1_\2').downcase
      "app/models/#{path}.rb"
    end

    def extract_keywords(file_path)
      basename = File.basename(file_path, ".*")
      # Split on underscores, camelCase, etc.
      basename.gsub(/([a-z])([A-Z])/, '\1_\2').downcase.split(/[_\-]/)
    end

    def extract_base_name(file_path)
      File.basename(file_path, ".*")
    end

    def log_qa_summary(results)
      logger.info("")
      logger.info("=== QA Summary ===")

      if results[:regression][:run]
        status = results[:regression][:success] ? "PASS" : "FAIL"
        logger.info("Regression: #{status} (#{results[:regression][:failures].count} failures)")
      end

      if results[:feature][:run]
        status = results[:feature][:success] ? "PASS" : "FAIL"
        logger.info("Feature QA: #{status} (#{results[:feature][:failures].count} failures)")
      end

      overall = results[:overall] ? "PASS" : "FAIL"
      logger.info("Overall: #{overall}")
    end
  end
end

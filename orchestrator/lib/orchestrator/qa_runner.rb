# frozen_string_literal: true

require "json"
require "open3"

module Orchestrator
  class QARunner
    MAX_FIX_ITERATIONS = 3

    attr_reader :claude, :logger, :config

    def initialize
      @claude = Claude.new(timeout: 300)
      @logger = Orchestrator.logger
      @config = Orchestrator.config
    end

    # Run full QA cycle with fix iterations
    def run_full_qa
      logger.banner("QA PHASE")

      iteration = 0

      loop do
        iteration += 1
        logger.info("QA Iteration #{iteration}/#{MAX_FIX_ITERATIONS}")

        # Run validations first
        validator = Validator.new
        validations_passed = validator.run_all

        unless validations_passed
          logger.error("Validation checks failed")
          return false if iteration >= MAX_FIX_ITERATIONS

          logger.info("Attempting to fix validation issues...")
          next
        end

        # Run Playwright tests
        test_result = run_playwright_tests

        if test_result[:success]
          logger.ok("All tests passed!")
          return true
        end

        logger.warn("Tests failed: #{test_result[:failed_count]} failures")

        break if iteration >= MAX_FIX_ITERATIONS

        # Attempt to fix failures
        logger.info("Analyzing failures and attempting fixes...")
        fix_test_failures(test_result[:failures])
      end

      logger.error("QA failed after #{iteration} iterations")
      false
    end

    # Run Playwright tests and collect results
    def run_playwright_tests
      logger.info("Running Playwright tests...")

      test_dir = File.join(@config.workspace, "logs/tests")
      return { success: true, failures: [] } unless File.directory?(test_dir)

      test_files = Dir.glob(File.join(test_dir, "*.spec.{mjs,js,ts}"))
      return { success: true, failures: [] } if test_files.empty?

      results = {
        success: true,
        total: 0,
        passed: 0,
        failed_count: 0,
        failures: []
      }

      test_files.each do |test_file|
        result = run_single_test_file(test_file)
        results[:total] += result[:total]
        results[:passed] += result[:passed]
        results[:failed_count] += result[:failures].count
        results[:failures].concat(result[:failures])
        results[:success] = false if result[:failures].any?
      end

      log_test_summary(results)
      results
    end

    private

    def run_single_test_file(test_file)
      logger.info("Running: #{File.basename(test_file)}")

      # Prepare output directory
      output_dir = File.join(@config.logs_dir, "playwright")
      FileUtils.mkdir_p(output_dir)

      # Run Playwright
      cmd = build_playwright_command(test_file, output_dir)
      stdout, stderr, status = Open3.capture3(cmd, chdir: @config.workspace)

      # Parse results
      parse_playwright_output(stdout, stderr, status)
    end

    def build_playwright_command(test_file, output_dir)
      [
        "npx playwright test",
        test_file,
        "--reporter=json",
        "--output=#{output_dir}",
        "--timeout=30000"
      ].join(" ")
    end

    def parse_playwright_output(stdout, stderr, status)
      result = {
        total: 0,
        passed: 0,
        failures: []
      }

      # Try to parse JSON output
      begin
        json_match = stdout.match(/\{.*"suites".*\}/m)
        if json_match
          data = JSON.parse(json_match[0])
          result[:total] = data["stats"]["expected"] || 0
          result[:passed] = data["stats"]["passed"] || 0

          # Extract failures
          extract_failures_from_json(data, result[:failures])
        end
      rescue JSON::ParserError
        # Fall back to stderr parsing
        parse_stderr_for_failures(stderr, result[:failures])
      end

      # If we couldn't parse, use exit status
      if result[:total].zero?
        result[:total] = 1
        result[:passed] = status.success? ? 1 : 0
        result[:failures] << { error: stderr } unless status.success?
      end

      result
    end

    def extract_failures_from_json(data, failures)
      return unless data["suites"]

      data["suites"].each do |suite|
        suite["specs"]&.each do |spec|
          spec["tests"]&.each do |test|
            next if test["status"] == "expected" || test["status"] == "passed"

            failures << {
              name: spec["title"],
              suite: suite["title"],
              error: test.dig("results", 0, "error", "message"),
              file: spec["file"],
              line: spec["line"]
            }
          end
        end
      end
    end

    def parse_stderr_for_failures(stderr, failures)
      stderr.scan(/Error: (.+?)(?=\n\n|\z)/m) do |error|
        failures << { error: error.first }
      end
    end

    def log_test_summary(results)
      logger.info("")
      logger.info("Test Results:")
      logger.info("  Total:  #{results[:total]}")
      logger.info("  Passed: #{results[:passed]}")
      logger.info("  Failed: #{results[:failed_count]}")

      if results[:failures].any?
        logger.info("")
        logger.info("Failures:")
        results[:failures].each do |failure|
          logger.error("  - #{failure[:name] || "Unknown"}: #{failure[:error]&.lines&.first&.strip}")
        end
      end
    end

    def fix_test_failures(failures)
      return if failures.empty?

      failures.each do |failure|
        logger.info("Attempting to fix: #{failure[:name] || failure[:error]&.lines&.first}")

        prompt = build_fix_prompt(failure)
        response = @claude.call(prompt)

        apply_fixes(response)
      end
    end

    def build_fix_prompt(failure)
      context = gather_failure_context(failure)

      <<~PROMPT
        A Playwright test has failed. Analyze the error and fix the code.

        TEST FAILURE:
        Name: #{failure[:name]}
        File: #{failure[:file]}:#{failure[:line]}
        Error: #{failure[:error]}

        #{context}

        IMPORTANT:
        - Fix the actual application code, not the test (unless the test is clearly wrong)
        - Use proper selectors that avoid strict mode violations
        - Ensure GraphQL queries match the backend schema
        - Output file blocks with ```filepath:/path/to/file format

        Provide the minimal fix needed.
      PROMPT
    end

    def gather_failure_context(failure)
      context_parts = []

      # Add test file if available
      if failure[:file] && File.exist?(failure[:file])
        context_parts << "TEST FILE:\n#{File.read(failure[:file])}"
      end

      # Add relevant component files based on error
      if failure[:error]
        error_text = failure[:error].to_s

        # Find mentioned files in error
        error_text.scan(%r{app/[^\s:]+}) do |path|
          full_path = File.join(@config.workspace, path)
          if File.exist?(full_path)
            context_parts << "#{path}:\n#{File.read(full_path)}"
          end
        end
      end

      context_parts.join("\n\n")
    end

    def apply_fixes(response)
      # Extract file blocks
      response.scan(/```(?:filepath:|[\w]+\s+filename=)([^\n]+)\n(.*?)```/m) do |path, content|
        clean_path = path.strip.sub(%r{^/}, "")
        full_path = File.join(@config.workspace, clean_path)

        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, content.strip)

        logger.file("Fixed: #{clean_path}")
      end
    end
  end
end

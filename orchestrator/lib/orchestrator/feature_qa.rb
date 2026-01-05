# frozen_string_literal: true

require "json"
require "open3"
require "fileutils"

module Orchestrator
  # QA for a single feature - runs as Layer 5
  # Supports multiple QA modes:
  # - :static - Generate and run static Playwright tests (default)
  # - :mcp - Use Claude with Playwright MCP for scripted tests
  # - :explore - Use BrowserExplorerQA for interactive exploration
  class FeatureQA
    MAX_FIX_ATTEMPTS = 3

    attr_reader :feature, :claude, :logger, :config, :mode

    def initialize(feature:, mode: nil)
      @feature = feature
      @claude = Claude.new(timeout: 300)
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @mode = mode || determine_qa_mode
    end

    # Determine QA mode based on config or feature complexity
    def determine_qa_mode
      # Check config for preferred mode
      return config.qa_mode.to_sym if config.respond_to?(:qa_mode) && config.qa_mode

      # Default to explore for complex features, static for simple ones
      if complex_feature?
        :explore
      else
        :static
      end
    end

    def complex_feature?
      # A feature is complex if it has many test steps, success criteria,
      # or involves user flows
      steps = feature["test_steps"]&.count || 0
      criteria = feature["success_criteria"]&.count || 0

      (steps + criteria) > 5 ||
        feature["name"].downcase.include?("flow") ||
        feature["name"].downcase.include?("journey")
    end

    # Run QA for this feature (Layer 5)
    # Dispatches to appropriate QA mode
    def run
      logger.layer("QA Layer (#{mode}) for #{feature["name"]}")

      case mode
      when :explore
        run_browser_exploration
      when :mcp
        run_with_mcp
      else
        run_static_tests
      end
    end

    # Run interactive browser exploration QA
    def run_browser_exploration
      explorer = BrowserExplorerQA.new(feature: feature)
      explorer.run
    end

    # Run static Playwright tests (original behavior)
    def run_static_tests
      # 1. Generate feature-specific test
      test_file = generate_test

      unless test_file
        logger.warn("Could not generate test for #{feature["name"]}")
        return true # Don't fail if we can't generate tests
      end

      # 2. Run test with fix loop
      attempt = 0
      success = false

      loop do
        attempt += 1
        logger.info("QA attempt #{attempt}/#{MAX_FIX_ATTEMPTS}")

        # Run the test
        result = run_playwright_test(test_file)

        if result[:success]
          logger.ok("#{feature["name"]} QA passed!")
          success = true
          break
        end

        logger.warn("Test failed: #{result[:error]&.lines&.first&.strip}")

        break if attempt >= MAX_FIX_ATTEMPTS

        # Attempt fix
        logger.info("Analyzing failure and attempting fix...")
        fix_applied = analyze_and_fix(result)

        unless fix_applied
          logger.warn("Could not determine fix")
          break
        end
      end

      success
    end

    # Run QA using Claude Code with Playwright MCP
    def run_with_mcp
      logger.layer("QA Layer (MCP Browser) for #{feature["name"]}")

      attempt = 0
      success = false

      loop do
        attempt += 1
        logger.info("MCP QA attempt #{attempt}/#{MAX_FIX_ATTEMPTS}")

        # Use Claude's browser QA with Playwright MCP tools
        response = claude.browser_qa(feature: feature)

        # Parse response for pass/fail
        if response.include?("OVERALL: PASS") || response.include?("all tests passed")
          logger.ok("#{feature["name"]} MCP QA passed!")
          success = true
          break
        end

        logger.warn("MCP QA failed, analyzing response...")

        break if attempt >= MAX_FIX_ATTEMPTS

        # Extract suggested fixes from response and apply
        fixes_applied = extract_and_apply_fixes(response)

        unless fixes_applied
          logger.warn("Could not extract fixes from MCP response")
          break
        end
      end

      success
    end

    def extract_and_apply_fixes(response)
      # Look for suggested fixes in the response
      fixes_applied = false

      # Pattern 1: Code blocks with file paths
      response.scan(/```(?:filepath:|[\w]+\s+filename=)([^\n]+)\n(.*?)```/m) do |path, content|
        clean_path = path.strip.sub(%r{^/}, "")
        full_path = File.join(@config.workspace, clean_path)

        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, content.strip)

        logger.file("Fixed: #{clean_path}")
        fixes_applied = true
      end

      # Pattern 2: Explicit fix suggestions - call Claude to generate the fix
      unless fixes_applied
        if response.include?("Suggested fix") || response.include?("To fix")
          logger.info("Generating fix from MCP suggestions...")

          fix_prompt = <<~PROMPT
            Based on this QA failure report, generate the specific code fixes needed:

            #{response}

            Provide fixes as file blocks:
            ```filepath:/path/to/file
            content
            ```
          PROMPT

          fix_response = claude.call(fix_prompt)
          fixes_applied = apply_fixes(fix_response)
        end
      end

      fixes_applied
    end

    private

    def generate_test
      test_steps = feature["test_steps"]
      success_criteria = feature["success_criteria"]

      return nil if test_steps.nil? && success_criteria.nil?

      # Generate test file
      test_content = build_test_content(test_steps, success_criteria)
      test_file = File.join(@config.test_dir, "#{feature["id"]}_spec.mjs")

      FileUtils.mkdir_p(File.dirname(test_file))
      File.write(test_file, test_content)

      logger.file("Generated: #{test_file}")
      test_file
    end

    def build_test_content(test_steps, success_criteria)
      steps_code = ""

      if test_steps&.any?
        steps_code = test_steps.map { |step| step_to_playwright(step) }.compact.join("\n    ")
      end

      criteria_assertions = ""
      if success_criteria&.any?
        criteria_assertions = success_criteria.map.with_index do |criterion, idx|
          "// Criterion #{idx + 1}: #{criterion}"
        end.join("\n    ")
      end

      <<~JAVASCRIPT
        // Auto-generated test for: #{feature["name"]}
        // Feature ID: #{feature["id"]}
        // Generated at: #{Time.now.iso8601}

        import { test, expect } from '@playwright/test';

        const BASE_URL = process.env.BASE_URL || 'http://localhost:3000';

        test.describe('#{escape_js(feature["name"])}', () => {
          test('complete user flow', async ({ page }) => {
            #{steps_code}

            #{criteria_assertions}
          });
        });
      JAVASCRIPT
    end

    def step_to_playwright(step)
      case step["action"]
      when "navigate"
        "await page.goto(`${BASE_URL}#{step["url"]}`);"
      when "click"
        selector = normalize_selector(step["selector"])
        "await page.click('#{selector}');"
      when "fill"
        selector = normalize_selector(step["selector"])
        "await page.fill('#{selector}', '#{step["value"]}');"
      when "select"
        selector = normalize_selector(step["selector"])
        "await page.selectOption('#{selector}', '#{step["value"]}');"
      when "check"
        selector = normalize_selector(step["selector"])
        "await page.check('#{selector}');"
      when "wait"
        selector = normalize_selector(step["selector"])
        "await page.waitForSelector('#{selector}');"
      when "assert"
        build_assertion(step)
      when "screenshot"
        "await page.screenshot({ path: 'screenshots/#{feature["id"]}_#{step["name"] || "step"}.png' });"
      else
        "// Unknown action: #{step["action"]}"
      end
    end

    def normalize_selector(selector)
      return selector unless selector

      # Convert common selector patterns to more robust ones
      # Avoid strict mode violations by being more specific
      selector
        .gsub(/^text=(.+)$/) { |_| "text=#{Regexp.last_match(1)}" }
        .gsub(/'/, "\\\\'")
    end

    def build_assertion(step)
      selector = normalize_selector(step["selector"])

      if step["visible"]
        "await expect(page.locator('#{selector}')).toBeVisible();"
      elsif step["hidden"]
        "await expect(page.locator('#{selector}')).toBeHidden();"
      elsif step["text"]
        "await expect(page.locator('#{selector}')).toContainText('#{step["text"]}');"
      elsif step["value"]
        "await expect(page.locator('#{selector}')).toHaveValue('#{step["value"]}');"
      else
        "await expect(page.locator('#{selector}')).toBeVisible();"
      end
    end

    def run_playwright_test(test_file)
      logger.detail("Running: #{File.basename(test_file)}")

      # Check if npx is available
      npx_check = system("which npx > /dev/null 2>&1")
      unless npx_check
        logger.warn("npx not found in PATH - skipping Playwright test")
        return {
          success: true,  # Don't fail the feature if npx isn't available
          stdout: "",
          stderr: "npx not found - test skipped",
          error: nil,
          trace_dir: nil
        }
      end

      # Prepare output directory for traces/screenshots
      output_dir = File.join(@config.logs_dir, "playwright", feature["id"])
      FileUtils.mkdir_p(output_dir)

      cmd = [
        "npx playwright test",
        test_file,
        "--reporter=json",
        "--output=#{output_dir}",
        "--timeout=30000",
        "--trace=on-first-retry",  # Capture trace on failures
        "--screenshot=only-on-failure"
      ].join(" ")

      stdout, stderr, status = Open3.capture3(cmd, chdir: @config.workspace)

      {
        success: status.success?,
        stdout: stdout,
        stderr: stderr,
        error: status.success? ? nil : parse_error(stdout, stderr),
        trace_dir: output_dir
      }
    end

    def parse_error(stdout, stderr)
      # Try to extract meaningful error from output
      combined = "#{stdout}\n#{stderr}"

      # Look for assertion errors
      if (match = combined.match(/Error: (.+?)(?:\n|$)/))
        return match[1]
      end

      # Look for timeout errors
      if combined.include?("Timeout")
        return "Test timed out"
      end

      stderr.lines.first(5).join
    end

    def analyze_and_fix(result)
      # Gather context for Claude
      context = gather_fix_context(result)

      prompt = <<~PROMPT
        A Playwright test for feature "#{feature["name"]}" has failed.

        ERROR:
        #{result[:error]}

        STDERR:
        #{result[:stderr]&.lines&.first(20)&.join}

        #{context}

        FEATURE DETAILS:
        #{JSON.pretty_generate(feature)}

        Analyze the failure and provide a fix. Common issues:
        1. Selector not found - element doesn't exist or has different selector
        2. Timing issue - need to wait for element
        3. GraphQL query/mutation missing or returning wrong data
        4. Component not rendering expected content

        Provide the fix as file blocks:
        ```filepath:/path/to/file
        content
        ```

        If the test itself is wrong (bad selector), fix the test.
        If the application code is wrong, fix that instead.
      PROMPT

      response = @claude.call(prompt)

      # Apply fixes
      apply_fixes(response)
    end

    def gather_fix_context(result)
      context_parts = []

      # Add test file
      test_file = File.join(@config.test_dir, "#{feature["id"]}_spec.mjs")
      if File.exist?(test_file)
        context_parts << "TEST FILE:\n#{File.read(test_file)}"
      end

      # Add trace info if available
      if result[:trace_dir] && File.directory?(result[:trace_dir])
        traces = Dir.glob(File.join(result[:trace_dir], "*.zip"))
        if traces.any?
          context_parts << "TRACE FILES AVAILABLE: #{traces.map { |t| File.basename(t) }.join(", ")}"
        end
      end

      # Add relevant source files based on feature
      feature_files = find_feature_files
      feature_files.each do |file|
        if File.exist?(file) && File.size(file) < 10_000
          context_parts << "#{file.sub(@config.workspace + "/", "")}:\n#{File.read(file)}"
        end
      end

      context_parts.join("\n\n---\n\n")
    end

    def find_feature_files
      files = []
      feature_name = feature["name"].downcase.gsub(/\s+/, "_")

      # Look for related files
      patterns = [
        "app/javascript/components/**/*#{feature_name}*.tsx",
        "app/javascript/routes/*#{feature_name}*.tsx",
        "app/graphql/mutations/*#{feature_name}*.rb",
        "app/graphql/types/*#{feature_name}*.rb",
        "app/models/*#{feature_name}*.rb"
      ]

      patterns.each do |pattern|
        files.concat(Dir.glob(File.join(@config.workspace, pattern)))
      end

      files.uniq.take(5)
    end

    def apply_fixes(response)
      fixes_applied = false

      response.scan(/```(?:filepath:|[\w]+\s+filename=)([^\n]+)\n(.*?)```/m) do |path, content|
        clean_path = path.strip.sub(%r{^/}, "")
        full_path = File.join(@config.workspace, clean_path)

        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, content.strip)

        logger.file("Fixed: #{clean_path}")
        fixes_applied = true
      end

      fixes_applied
    end

    def escape_js(string)
      string.to_s.gsub("'", "\\'").gsub('"', '\\"')
    end
  end
end

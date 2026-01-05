# frozen_string_literal: true

module Orchestrator
  class TestGenerator
    attr_reader :claude, :logger, :config

    def initialize
      @claude = Claude.new(timeout: 300)
      @logger = Orchestrator.logger
      @config = Orchestrator.config
    end

    # Generate tests from features data
    def generate_from_features(features_data)
      logger.banner("TEST GENERATION")

      features = features_data["features"]
      return [] if features.empty?

      tests = []

      features.each do |feature|
        logger.info("Generating tests for: #{feature["name"]}")

        feature_tests = generate_feature_tests(feature)
        tests.concat(feature_tests)
      end

      # Write combined test file
      write_test_file(tests) unless tests.empty?

      logger.ok("Generated #{tests.count} tests")
      tests
    end

    # Generate tests for a single feature
    def generate_feature_tests(feature)
      tests = []

      # Use predefined test_steps if available
      if feature["test_steps"]&.any?
        tests << build_test_from_steps(feature)
      end

      # Generate tests for success criteria
      feature["success_criteria"]&.each_with_index do |criterion, idx|
        tests << build_criterion_test(feature, criterion, idx)
      end

      tests.compact
    end

    private

    def build_test_from_steps(feature)
      steps = feature["test_steps"].map { |step| step_to_playwright(step) }.compact

      {
        name: "#{feature["name"]} - User Flow",
        feature_id: feature["id"],
        steps: steps
      }
    end

    def build_criterion_test(feature, criterion, index)
      {
        name: "#{feature["name"]} - Criterion #{index + 1}",
        feature_id: feature["id"],
        criterion: criterion,
        steps: []  # Will be filled by Claude if needed
      }
    end

    def step_to_playwright(step)
      case step["action"]
      when "navigate"
        "await page.goto('#{step["url"]}');"
      when "click"
        "await page.click('#{step["selector"]}');"
      when "fill"
        "await page.fill('#{step["selector"]}', '#{step["value"]}');"
      when "select"
        "await page.selectOption('#{step["selector"]}', '#{step["value"]}');"
      when "check"
        "await page.check('#{step["selector"]}');"
      when "uncheck"
        "await page.uncheck('#{step["selector"]}');"
      when "wait"
        "await page.waitForSelector('#{step["selector"]}');"
      when "assert"
        build_assertion(step)
      when "screenshot"
        "await page.screenshot({ path: '#{step["path"] || "screenshot.png"}' });"
      else
        "// Unknown action: #{step["action"]}"
      end
    end

    def build_assertion(step)
      selector = step["selector"]

      if step["visible"]
        "await expect(page.locator('#{selector}')).toBeVisible();"
      elsif step["hidden"]
        "await expect(page.locator('#{selector}')).toBeHidden();"
      elsif step["text"]
        "await expect(page.locator('#{selector}')).toContainText('#{step["text"]}');"
      elsif step["value"]
        "await expect(page.locator('#{selector}')).toHaveValue('#{step["value"]}');"
      elsif step["count"]
        "await expect(page.locator('#{selector}')).toHaveCount(#{step["count"]});"
      else
        "await expect(page.locator('#{selector}')).toBeVisible();"
      end
    end

    def write_test_file(tests)
      test_content = generate_test_file_content(tests)
      test_file = File.join(@config.workspace, "logs/tests/generated_e2e.spec.mjs")

      FileUtils.mkdir_p(File.dirname(test_file))
      File.write(test_file, test_content)

      logger.file("Generated: logs/tests/generated_e2e.spec.mjs")
    end

    def generate_test_file_content(tests)
      <<~JAVASCRIPT
        // Auto-generated E2E tests by Orchestrator
        // Generated at: #{Time.now.iso8601}

        import { test, expect } from '@playwright/test';

        const BASE_URL = process.env.BASE_URL || 'http://localhost:3000';

        test.describe('Generated Feature Tests', () => {
          test.beforeEach(async ({ page }) => {
            // Common setup
          });

        #{tests.map { |t| generate_single_test(t) }.join("\n\n")}
        });
      JAVASCRIPT
    end

    def generate_single_test(test_data)
      steps = test_data[:steps].join("\n    ")
      steps = "// TODO: Implement test steps" if steps.empty?

      <<~JAVASCRIPT
          test('#{escape_js(test_data[:name])}', async ({ page }) => {
            #{steps}
          });
      JAVASCRIPT
    end

    def escape_js(string)
      string.gsub("'", "\\'").gsub('"', '\\"')
    end
  end
end

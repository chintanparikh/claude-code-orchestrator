# frozen_string_literal: true

require "json"
require "open3"

module Orchestrator
  # Interface with Claude Code's Playwright MCP for browser automation
  # This provides a programmatic way to use MCP tools for testing
  class PlaywrightMCP
    attr_reader :logger, :config, :base_url

    def initialize(base_url: "http://localhost:3000")
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @base_url = base_url
      @screenshot_dir = File.join(@config.screenshots_dir, Time.now.strftime("%Y%m%d_%H%M%S"))
      FileUtils.mkdir_p(@screenshot_dir)
    end

    # Run a complete test scenario using Claude with MCP tools
    def run_scenario(name:, steps:, assertions:)
      logger.info("Running MCP scenario: #{name}")

      prompt = build_scenario_prompt(name, steps, assertions)

      # Call Claude Code CLI with MCP tools enabled
      result = call_claude_with_mcp(prompt)

      parse_scenario_result(result)
    end

    # Interactive browser session for debugging
    def interactive_debug(feature:, error:)
      prompt = <<~PROMPT
        Debug session for feature: #{feature["name"]}

        Error encountered:
        #{error}

        Using the Playwright MCP tools, please:
        1. Navigate to the relevant page
        2. Inspect the current state
        3. Take a screenshot
        4. Identify the root cause
        5. Suggest a fix

        Available tools:
        - Use browser navigation to go to pages
        - Use screenshot to capture current state
        - Use click/fill to interact with elements
        - Use console to check for JavaScript errors

        Be thorough in your investigation.
      PROMPT

      call_claude_with_mcp(prompt)
    end

    # Validate a specific user flow
    def validate_flow(flow_name:, url:, actions:, expected:)
      logger.info("Validating flow: #{flow_name}")

      prompt = <<~PROMPT
        Validate the following user flow: #{flow_name}

        1. Navigate to: #{base_url}#{url}
        2. Perform these actions in order:
        #{actions.map.with_index { |a, i| "   #{i + 1}. #{a}" }.join("\n")}

        3. Verify these expectations:
        #{expected.map.with_index { |e, i| "   #{i + 1}. #{e}" }.join("\n")}

        Use Playwright MCP tools to execute this flow.
        Take screenshots at key points.
        Report PASS or FAIL with details.
      PROMPT

      result = call_claude_with_mcp(prompt)

      {
        flow: flow_name,
        passed: result.include?("PASS"),
        details: result,
        screenshots: list_screenshots
      }
    end

    # Run visual regression test
    def visual_regression(page_url:, baseline_name:)
      screenshot_path = take_screenshot(page_url, baseline_name)

      baseline_path = File.join(@config.screenshots_dir, "baselines", "#{baseline_name}.png")

      if File.exist?(baseline_path)
        # Compare with baseline
        compare_screenshots(baseline_path, screenshot_path)
      else
        # Create baseline
        FileUtils.mkdir_p(File.dirname(baseline_path))
        FileUtils.cp(screenshot_path, baseline_path)
        logger.info("Created baseline: #{baseline_name}")
        { match: true, baseline_created: true }
      end
    end

    private

    def build_scenario_prompt(name, steps, assertions)
      <<~PROMPT
        Execute test scenario: #{name}

        BASE URL: #{base_url}

        STEPS TO EXECUTE:
        #{steps.map.with_index { |s, i| "#{i + 1}. #{s}" }.join("\n")}

        ASSERTIONS TO VERIFY:
        #{assertions.map.with_index { |a, i| "#{i + 1}. #{a}" }.join("\n")}

        Instructions:
        - Use Playwright MCP tools to execute each step
        - Take a screenshot after each major step
        - Verify each assertion
        - If any step fails, capture the error and screenshot
        - Report detailed results

        Output format:
        - STEP 1: [PASS/FAIL] - description
        - STEP 2: [PASS/FAIL] - description
        ...
        - ASSERTION 1: [PASS/FAIL] - description
        ...
        - OVERALL: [PASS/FAIL]
      PROMPT
    end

    def call_claude_with_mcp(prompt)
      # Build Claude Code command with MCP tools
      # The actual MCP integration depends on Claude Code's MCP server configuration

      cmd = [
        "claude",
        "--print",  # Print response without interactive mode
        "--allowedTools", "mcp__playwright__*,mcp__puppeteer__*,Bash,Read,Write",
        "-p", prompt.gsub('"', '\\"')
      ].join(" ")

      logger.detail("Calling Claude with MCP tools...")

      stdout, stderr, status = Open3.capture3(cmd, chdir: @config.workspace)

      unless status.success?
        logger.error("Claude MCP call failed: #{stderr}")
        return "ERROR: #{stderr}"
      end

      stdout
    end

    def take_screenshot(url, name)
      screenshot_path = File.join(@screenshot_dir, "#{name}_#{Time.now.to_i}.png")

      # Use Playwright CLI directly for screenshot
      cmd = [
        "npx playwright screenshot",
        "#{base_url}#{url}",
        screenshot_path,
        "--wait-for-timeout=2000"
      ].join(" ")

      system(cmd, chdir: @config.workspace)

      screenshot_path
    end

    def compare_screenshots(baseline, current)
      # Use pixelmatch or similar for comparison
      # For now, just check if files exist and have same size
      baseline_size = File.size(baseline)
      current_size = File.size(current)

      diff_percent = ((baseline_size - current_size).abs.to_f / baseline_size * 100).round(2)

      {
        match: diff_percent < 5,  # Allow 5% size difference
        diff_percent: diff_percent,
        baseline: baseline,
        current: current
      }
    end

    def list_screenshots
      Dir.glob(File.join(@screenshot_dir, "*.png")).map do |path|
        {
          path: path,
          name: File.basename(path),
          size: File.size(path),
          time: File.mtime(path)
        }
      end
    end

    def parse_scenario_result(output)
      passed = output.include?("OVERALL: PASS") || output.include?("PASS")
      failed_steps = output.scan(/STEP \d+: FAIL/).count
      failed_assertions = output.scan(/ASSERTION \d+: FAIL/).count

      {
        passed: passed && failed_steps.zero? && failed_assertions.zero?,
        output: output,
        failed_steps: failed_steps,
        failed_assertions: failed_assertions,
        screenshots: list_screenshots
      }
    end
  end
end

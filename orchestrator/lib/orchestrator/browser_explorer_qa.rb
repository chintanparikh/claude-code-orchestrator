# frozen_string_literal: true

require "json"
require "open3"
require "fileutils"

module Orchestrator
  # Browser Explorer QA - Uses Chromium via Claude Code MCP to interactively
  # explore the application, discover issues, and fix them automatically.
  #
  # Unlike static test generation, this explores the app dynamically using
  # Claude's vision and browser control capabilities.
  class BrowserExplorerQA
    MAX_EXPLORATION_ROUNDS = 3
    MAX_FIX_ATTEMPTS = 3

    attr_reader :feature, :claude, :logger, :config, :base_url

    def initialize(feature:, base_url: nil)
      @feature = feature
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @base_url = base_url || @config.qa_base_url || "http://localhost:3000"
      @screenshots_dir = File.join(@config.screenshots_dir, feature["id"])
      @issues_found = []
      @fixes_applied = []
      FileUtils.mkdir_p(@screenshots_dir)
    end

    # Main entry point - explore the app and fix any issues found
    def run
      logger.layer("Browser Explorer QA for #{feature["name"]}")

      # Ensure the server is running
      unless server_healthy?
        logger.error("Server not responding at #{base_url}")
        return false
      end

      success = false
      round = 0

      loop do
        round += 1
        logger.info("Exploration round #{round}/#{MAX_EXPLORATION_ROUNDS}")

        # Phase 1: Explore and discover issues
        issues = explore_and_discover

        if issues.empty?
          logger.ok("No issues found - feature passes QA!")
          success = true
          break
        end

        logger.warn("Found #{issues.count} issue(s)")
        @issues_found.concat(issues)

        break if round >= MAX_EXPLORATION_ROUNDS

        # Phase 2: Attempt to fix issues
        fixes_applied = attempt_fixes(issues)

        if fixes_applied.zero?
          logger.warn("Could not apply any fixes")
          break
        end

        logger.info("Applied #{fixes_applied} fix(es), re-exploring...")
      end

      # Generate report
      generate_qa_report

      success
    end

    private

    def server_healthy?
      require "net/http"
      uri = URI(base_url)
      http = Net::HTTP.new(uri.host, uri.port)
      http.open_timeout = 5
      http.read_timeout = 5
      request = Net::HTTP::Get.new(uri)
      response = http.request(request)
      # Accept any HTTP response - even 500 errors mean the server is running
      # The browser exploration will discover and report the actual errors
      true
    rescue StandardError => e
      logger.detail("Server health check failed: #{e.message}")
      false
    end

    # Use Claude with Playwright MCP to explore the feature
    def explore_and_discover
      logger.info("Exploring feature with Chromium browser...")

      # Determine entry points for this feature
      entry_points = determine_entry_points

      prompt = build_exploration_prompt(entry_points)

      # Call Claude with browser tools enabled
      response = call_claude_browser_explorer(prompt)

      # Parse issues from response
      parse_discovered_issues(response)
    end

    def determine_entry_points
      entry_points = []

      # Use feature test_steps for initial URLs if available
      if feature["test_steps"]&.any?
        feature["test_steps"].each do |step|
          if step["action"] == "navigate" && step["url"]
            entry_points << step["url"]
          end
        end
      end

      # Add common entry points based on feature type
      feature_name = feature["name"].downcase

      if feature_name.include?("login") || feature_name.include?("auth")
        entry_points << "/login"
        entry_points << "/signin"
      elsif feature_name.include?("register") || feature_name.include?("signup")
        entry_points << "/register"
        entry_points << "/signup"
      elsif feature_name.include?("dashboard")
        entry_points << "/dashboard"
        entry_points << "/"
      elsif feature_name.include?("profile")
        entry_points << "/profile"
        entry_points << "/settings"
      end

      # Default to root
      entry_points << "/" if entry_points.empty?

      entry_points.uniq
    end

    def build_exploration_prompt(entry_points)
      <<~PROMPT
        You are a QA engineer exploring a web application using a browser.
        Your task is to thoroughly test the following feature and find any issues.

        FEATURE: #{feature["name"]}
        DESCRIPTION: #{feature["description"]}

        SUCCESS CRITERIA:
        #{(feature["success_criteria"] || []).map.with_index { |c, i| "#{i + 1}. #{c}" }.join("\n")}

        TEST STEPS (if defined):
        #{(feature["test_steps"] || []).map.with_index { |s, i| "#{i + 1}. #{s["action"]}: #{s.except("action").to_json}" }.join("\n")}

        BASE URL: #{base_url}
        ENTRY POINTS TO EXPLORE: #{entry_points.join(", ")}

        INSTRUCTIONS:
        1. Navigate to each entry point
        2. Take a screenshot of the initial state
        3. Interact with the UI - click buttons, fill forms, navigate links
        4. Check for these common issues:
           - JavaScript console errors
           - Broken layouts or styling issues
           - Missing elements or text
           - Buttons/links that don't work
           - Forms that don't submit properly
           - Error messages displayed to users
           - Slow or unresponsive interactions
           - Missing data or incorrect content
        5. Verify each success criterion is met
        6. Take screenshots of any issues found

        For each page/screen you visit:
        - Screenshot first
        - Check browser console for errors
        - Try interacting with key elements
        - Verify expected content is present

        OUTPUT FORMAT:
        Report your findings in this exact format:

        ## EXPLORATION SUMMARY
        [Brief summary of what you explored]

        ## SCREENSHOTS TAKEN
        - screenshot_1: [description]
        - screenshot_2: [description]

        ## ISSUES FOUND
        For each issue, use this format:

        ### ISSUE: [Short title]
        - TYPE: [console_error|visual|functional|content|performance]
        - SEVERITY: [critical|high|medium|low]
        - LOCATION: [URL or component where found]
        - DESCRIPTION: [Detailed description]
        - EXPECTED: [What should happen]
        - ACTUAL: [What actually happened]
        - SUGGESTED_FIX: [How to fix it, with file paths if known]
        - SCREENSHOT: [screenshot filename if captured]

        ## SUCCESS CRITERIA CHECK
        For each criterion:
        - [PASS/FAIL] Criterion text - explanation

        ## OVERALL RESULT
        PASS or FAIL with summary
      PROMPT
    end

    def call_claude_browser_explorer(prompt)
      # Use Claude CLI with Playwright MCP tools enabled
      # The user must have the Playwright MCP server configured in Claude Code

      cmd = [
        "claude",
        "--model", config.claude_model,
        "--print",
        "--dangerously-skip-permissions",
        "--allowedTools", browser_tools.join(",")
      ]

      logger.detail("Starting browser exploration with Claude...")

      stdout_str = ""
      stderr_str = ""

      begin
        Timeout.timeout(600) do # 10 minute timeout for exploration
          Open3.popen3(*cmd, chdir: config.workspace) do |stdin, stdout, stderr, wait_thr|
            stdin.write(prompt)
            stdin.close

            stdout_str = stdout.read
            stderr_str = stderr.read

            wait_thr.value
          end
        end
      rescue Timeout::Error
        logger.error("Browser exploration timed out after 10 minutes")
        return "ERROR: Exploration timed out"
      rescue StandardError => e
        logger.error("Browser exploration failed: #{e.message}")
        return "ERROR: #{e.message}"
      end

      # Save response for debugging
      log_file = File.join(config.logs_dir, "browser_explore_#{feature["id"]}_#{Time.now.to_i}.txt")
      File.write(log_file, stdout_str)
      logger.detail("Exploration log saved: #{log_file}")

      stdout_str
    end

    def browser_tools
      [
        # Playwright MCP tools
        "mcp__playwright__browser_navigate",
        "mcp__playwright__browser_screenshot",
        "mcp__playwright__browser_click",
        "mcp__playwright__browser_type",
        "mcp__playwright__browser_fill",
        "mcp__playwright__browser_select_option",
        "mcp__playwright__browser_hover",
        "mcp__playwright__browser_evaluate",
        "mcp__playwright__browser_wait_for_selector",
        "mcp__playwright__browser_get_content",
        "mcp__playwright__browser_console_messages",
        # Also allow file reading for context
        "Read",
        "Glob",
        "Grep"
      ]
    end

    def parse_discovered_issues(response)
      issues = []

      # Parse ISSUE blocks from response
      response.scan(/### ISSUE: (.+?)(?=### ISSUE:|## SUCCESS|## OVERALL|\z)/m) do |issue_block|
        issue_text = issue_block[0]

        issue = {
          title: issue_text.lines.first&.strip,
          type: extract_field(issue_text, "TYPE"),
          severity: extract_field(issue_text, "SEVERITY"),
          location: extract_field(issue_text, "LOCATION"),
          description: extract_field(issue_text, "DESCRIPTION"),
          expected: extract_field(issue_text, "EXPECTED"),
          actual: extract_field(issue_text, "ACTUAL"),
          suggested_fix: extract_field(issue_text, "SUGGESTED_FIX"),
          screenshot: extract_field(issue_text, "SCREENSHOT"),
          raw: issue_text
        }

        issues << issue if issue[:title] && issue[:type]
      end

      # Also check for overall failure
      if response.include?("OVERALL RESULT") && response.include?("FAIL")
        # If no specific issues parsed but overall failed, create a generic issue
        if issues.empty?
          issues << {
            title: "Feature QA Failed",
            type: "functional",
            severity: "high",
            description: "Feature did not pass QA verification",
            raw: response
          }
        end
      end

      issues
    end

    def extract_field(text, field_name)
      if (match = text.match(/- #{field_name}:\s*(.+?)(?=\n- [A-Z]|\n###|\n##|\z)/m))
        match[1].strip
      end
    end

    def attempt_fixes(issues)
      fixes_count = 0

      # Sort by severity - fix critical/high first
      sorted_issues = issues.sort_by do |issue|
        case issue[:severity]&.downcase
        when "critical" then 0
        when "high" then 1
        when "medium" then 2
        else 3
        end
      end

      sorted_issues.each do |issue|
        next unless issue[:suggested_fix]

        logger.info("Attempting fix for: #{issue[:title]}")

        if apply_fix(issue)
          fixes_count += 1
          @fixes_applied << issue
        end
      end

      fixes_count
    end

    def apply_fix(issue)
      # Build a prompt for Claude to generate the actual fix
      prompt = <<~PROMPT
        An issue was discovered during QA testing. Please provide the exact code fix.

        ISSUE: #{issue[:title]}
        TYPE: #{issue[:type]}
        LOCATION: #{issue[:location]}
        DESCRIPTION: #{issue[:description]}
        EXPECTED: #{issue[:expected]}
        ACTUAL: #{issue[:actual]}

        SUGGESTED FIX DIRECTION:
        #{issue[:suggested_fix]}

        FEATURE CONTEXT:
        #{JSON.pretty_generate(feature)}

        WORKSPACE: #{config.workspace}

        Analyze the issue and provide the fix. Return code changes as:

        ```filepath:relative/path/to/file.ext
        // complete file content
        ```

        Or for shell commands:
        ```bash
        command here
        ```

        Be specific and provide complete, working code.
      PROMPT

      # Call Claude to generate fix (no browser tools needed)
      cmd = [
        "claude",
        "--model", config.coding_model,
        "--print",
        "--dangerously-skip-permissions",
        "--allowedTools", "Read,Glob,Grep,Write,Edit,Bash"
      ]

      stdout_str = ""
      begin
        Timeout.timeout(300) do
          Open3.popen3(*cmd, chdir: config.workspace) do |stdin, stdout, stderr, wait_thr|
            stdin.write(prompt)
            stdin.close
            stdout_str = stdout.read
            wait_thr.value
          end
        end
      rescue StandardError => e
        logger.error("Fix generation failed: #{e.message}")
        return false
      end

      # Extract and apply file changes
      apply_code_changes(stdout_str)
    end

    def apply_code_changes(response)
      changes_applied = false

      # Extract filepath blocks
      response.scan(/```filepath:([^\n]+)\n(.*?)```/m) do |path, content|
        clean_path = path.strip.sub(%r{^/}, "")
        full_path = File.join(config.workspace, clean_path)

        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, content.strip)

        logger.file("Applied fix: #{clean_path}")
        changes_applied = true
      end

      # Extract and run bash commands
      response.scan(/```bash\n(.*?)```/m) do |cmd|
        command = cmd[0].strip
        next if command.empty?

        logger.detail("Running: #{command}")
        system(command, chdir: config.workspace)
        changes_applied = true
      end

      changes_applied
    end

    def generate_qa_report
      report_path = File.join(config.logs_dir, "qa_report_#{feature["id"]}_#{Time.now.to_i}.md")

      report = <<~REPORT
        # QA Report: #{feature["name"]}

        **Feature ID:** #{feature["id"]}
        **Generated:** #{Time.now.iso8601}
        **Base URL:** #{base_url}

        ## Summary

        - **Issues Found:** #{@issues_found.count}
        - **Fixes Applied:** #{@fixes_applied.count}
        - **Status:** #{@issues_found.count == @fixes_applied.count ? "PASSED" : "NEEDS ATTENTION"}

        ## Issues Found

        #{@issues_found.map.with_index { |i, idx| format_issue(i, idx + 1) }.join("\n\n")}

        ## Fixes Applied

        #{@fixes_applied.map { |f| "- #{f[:title]}" }.join("\n")}

        ## Feature Details

        ```json
        #{JSON.pretty_generate(feature)}
        ```
      REPORT

      File.write(report_path, report)
      logger.info("QA report saved: #{report_path}")
    end

    def format_issue(issue, num)
      <<~ISSUE
        ### #{num}. #{issue[:title]}

        - **Type:** #{issue[:type]}
        - **Severity:** #{issue[:severity]}
        - **Location:** #{issue[:location]}

        **Description:** #{issue[:description]}

        **Expected:** #{issue[:expected]}

        **Actual:** #{issue[:actual]}
      ISSUE
    end
  end
end

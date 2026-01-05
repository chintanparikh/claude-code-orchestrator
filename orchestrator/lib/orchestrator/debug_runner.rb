# frozen_string_literal: true

require "json"
require "open3"

module Orchestrator
  # Debug Phase Runner
  # Starts the dev server, opens Chrome, and enters an iterative debug loop
  # where Claude Code detects and fixes issues until the app works
  class DebugRunner
    MAX_DEBUG_ITERATIONS = 10
    SERVER_START_TIMEOUT = 60

    attr_reader :config, :state, :logger, :workspace, :tech_stack

    def initialize(config: nil, workspace: nil)
      @config = config || Orchestrator.config
      @workspace = workspace || @config.workspace
      @state = State.new(config: @config)
      @logger = Orchestrator.logger
      @tech_stack = nil
      @debug_log_file = File.join(@config.logs_dir, "debug_session.json")
      @response_file = File.join(@config.logs_dir, "debug_response.json")
    end

    # Main entry point
    # Returns :complete, :in_progress, :skipped, :failed
    def run
      logger.banner("DEBUG PHASE")

      # Check if debug is enabled
      unless @config.enable_debug_phase
        logger.info("Debug phase disabled, skipping...")
        return :skipped
      end

      # Detect tech stack for server commands
      detect_tech_stack

      # Check current debug state
      debug_state = load_debug_state

      case debug_state[:status]
      when "not_started"
        start_debug_session
      when "server_running", "awaiting_check"
        check_for_user_response
      when "awaiting_fix"
        check_for_fix_completion
      when "completed"
        logger.ok("Debug phase already completed!")
        :complete
      when "max_iterations_reached"
        logger.error("Max debug iterations reached - manual intervention required")
        :failed
      else
        start_debug_session
      end
    end

    # Reset debug state for fresh start
    def reset!
      File.delete(@debug_log_file) if File.exist?(@debug_log_file)
      File.delete(@response_file) if File.exist?(@response_file)
      logger.info("Debug state reset")
    end

    private

    def detect_tech_stack
      detector = TechStackDetector.new(@workspace, config: @config)
      @tech_stack = detector.detect
    end

    def start_debug_session
      logger.info("Starting debug session...")

      # Get server start command based on tech stack
      server_cmd = determine_server_command
      unless server_cmd
        logger.error("Could not determine server start command for detected tech stack")
        logger.info("Detected frameworks: #{@tech_stack[:frameworks]&.map { |f| f[:name] }&.join(', ') || 'none'}")
        return :failed
      end

      logger.info("Server command: #{server_cmd}")

      # Determine the base URL
      base_url = determine_base_url

      # Save debug state
      save_debug_state({
        status: "server_running",
        server_command: server_cmd,
        base_url: base_url,
        iteration: 0,
        issues_found: [],
        fixes_applied: [],
        started_at: Time.now.iso8601
      })

      # Output instructions for Claude Code
      output_debug_instructions(server_cmd, base_url, 0)

      :in_progress
    end

    def determine_server_command
      frameworks = @tech_stack[:frameworks] || []
      framework_names = frameworks.map { |f| f[:name] }

      if framework_names.include?(:rails)
        "bundle exec rails server -p 3000"
      elsif framework_names.include?(:nextjs)
        detect_package_manager_run("dev")
      elsif framework_names.include?(:nuxt)
        detect_package_manager_run("dev")
      elsif framework_names.include?(:remix)
        detect_package_manager_run("dev")
      elsif framework_names.include?(:vite)
        detect_package_manager_run("dev")
      elsif framework_names.include?(:django)
        "python manage.py runserver 0.0.0.0:8000"
      elsif framework_names.include?(:flask)
        "flask run --host=0.0.0.0 --port=5000"
      elsif framework_names.include?(:fastapi)
        "uvicorn main:app --reload --host 0.0.0.0 --port 8000"
      elsif framework_names.include?(:express) || framework_names.include?(:fastify) || framework_names.include?(:nestjs)
        detect_package_manager_run("start") || detect_package_manager_run("dev")
      elsif framework_names.include?(:gin) || framework_names.include?(:echo) || framework_names.include?(:fiber) || framework_names.include?(:chi)
        "go run ."
      else
        # Fallback: try common Node.js commands
        detect_package_manager_run("dev") || detect_package_manager_run("start")
      end
    end

    def detect_package_manager_run(script)
      if File.exist?(File.join(@workspace, "pnpm-lock.yaml"))
        "pnpm run #{script}"
      elsif File.exist?(File.join(@workspace, "yarn.lock"))
        "yarn #{script}"
      elsif File.exist?(File.join(@workspace, "bun.lockb"))
        "bun run #{script}"
      elsif File.exist?(File.join(@workspace, "package-lock.json")) || File.exist?(File.join(@workspace, "package.json"))
        "npm run #{script}"
      end
    end

    def determine_base_url
      frameworks = @tech_stack[:frameworks] || []
      framework_names = frameworks.map { |f| f[:name] }

      port = if framework_names.include?(:django)
               8000
             elsif framework_names.include?(:flask)
               5000
             elsif framework_names.include?(:fastapi)
               8000
             else
               3000
             end

      @config.qa_base_url || "http://localhost:#{port}"
    end

    def output_debug_instructions(server_cmd, base_url, iteration)
      puts ""
      puts "CLAUDE_ACTION_REQUIRED: DEBUG_LOOP"
      puts "Instance: #{@config.instance_id}" if @config.instance_id
      puts ""
      puts "=" * 60
      puts "DEBUG PHASE - Iteration #{iteration + 1}/#{MAX_DEBUG_ITERATIONS}"
      puts "=" * 60
      puts ""
      puts "## Step 1: Start the Development Server"
      puts ""
      puts "Run this command in the workspace (run in background):"
      puts "```bash"
      puts "cd #{@workspace} && #{server_cmd}"
      puts "```"
      puts ""
      puts "Use Bash tool with run_in_background: true"
      puts ""
      puts "## Step 2: Wait for Server Health"
      puts ""
      puts "Poll #{base_url} until it responds (may take up to #{SERVER_START_TIMEOUT}s):"
      puts "```bash"
      puts "curl -s -o /dev/null -w '%{http_code}' #{base_url}"
      puts "```"
      puts ""
      puts "## Step 3: Open Chrome with DevTools"
      puts ""
      puts "```bash"
      puts "open -a 'Google Chrome' --args --auto-open-devtools-for-tabs '#{base_url}'"
      puts "```"
      puts ""
      puts "## Step 4: Check for Issues"
      puts ""
      puts "Look for issues in the browser:"
      puts "1. **Console errors** - Check browser DevTools Console tab"
      puts "2. **Network errors** - Check Network tab for failed requests (4xx/5xx)"
      puts "3. **Visual issues** - Screenshot and analyze the page"
      puts "4. **Functionality issues** - Try clicking buttons, submitting forms"
      puts ""
      puts "If using Playwright MCP, you can use:"
      puts "- `browser_console_messages` - Get console logs"
      puts "- `browser_screenshot` - Capture the screen"
      puts "- `browser_network_requests` - Check network activity"
      puts ""
      puts "## Step 5: Report Results"
      puts ""
      puts "Save your findings to: #{@response_file}"
      puts ""
      puts "If NO issues found and app works:"
      puts "```json"
      puts '{"status": "success", "message": "App is working correctly"}'
      puts "```"
      puts ""
      puts "If issues found, fix them first, then report:"
      puts "```json"
      puts "{"
      puts '  "status": "fixed",'
      puts '  "issues_found": ['
      puts "    {"
      puts '      "type": "console_error|network_error|visual|functional",'
      puts '      "description": "Description of the issue",'
      puts '      "details": "Error message or stack trace"'
      puts "    }"
      puts "  ],"
      puts '  "fixes_applied": ['
      puts '    {"file": "path/to/file", "description": "What was fixed"}'
      puts "  ]"
      puts "}"
      puts "```"
      puts ""
      puts "## Step 6: Re-run Debug Phase"
      puts ""
      puts "After saving response, re-run to continue:"
      orchestrator_dir = File.expand_path("../..", __dir__)
      instance_flag = @config.instance_id ? " --instance #{@config.instance_id}" : ""
      puts "```bash"
      puts "cd #{orchestrator_dir} && bundle exec bin/orchestrate debug#{instance_flag}"
      puts "```"
      puts ""
    end

    def check_for_user_response
      unless File.exist?(@response_file)
        debug_state = load_debug_state
        logger.info("Waiting for debug response at: #{@response_file}")
        output_debug_instructions(
          debug_state[:server_command],
          debug_state[:base_url],
          debug_state[:iteration] || 0
        )
        return :in_progress
      end

      response = JSON.parse(File.read(@response_file), symbolize_names: true)
      debug_state = load_debug_state

      case response[:status]
      when "success"
        logger.ok("Debug phase complete - app is working!")
        save_debug_state(debug_state.merge(
          status: "completed",
          completed_at: Time.now.iso8601
        ))
        cleanup_response_file
        :complete

      when "fixed"
        logger.info("Fixes applied, re-checking...")
        issues = response[:issues_found] || []
        fixes = response[:fixes_applied] || []

        debug_state[:issues_found] ||= []
        debug_state[:issues_found].concat(issues)
        debug_state[:fixes_applied] ||= []
        debug_state[:fixes_applied].concat(fixes)
        debug_state[:iteration] = (debug_state[:iteration] || 0) + 1
        debug_state[:status] = "server_running"

        save_debug_state(debug_state)
        cleanup_response_file

        if debug_state[:iteration] >= MAX_DEBUG_ITERATIONS
          logger.error("Max debug iterations (#{MAX_DEBUG_ITERATIONS}) reached!")
          logger.info("Total issues found: #{debug_state[:issues_found].length}")
          logger.info("Total fixes applied: #{debug_state[:fixes_applied].length}")
          save_debug_state(debug_state.merge(status: "max_iterations_reached"))
          return :failed
        end

        logger.info("Starting iteration #{debug_state[:iteration] + 1}...")
        output_debug_instructions(
          debug_state[:server_command],
          debug_state[:base_url],
          debug_state[:iteration]
        )
        :in_progress

      when "issues_found"
        # Legacy: if they report issues without fixing
        logger.warn("Issues found but not fixed - please fix and report with status: 'fixed'")
        debug_state[:status] = "awaiting_fix"
        save_debug_state(debug_state)
        output_fix_reminder(response[:issues] || response[:issues_found] || [])
        :in_progress

      else
        logger.warn("Unknown response status: #{response[:status]}")
        :in_progress
      end
    rescue JSON::ParserError => e
      logger.error("Failed to parse debug response: #{e.message}")
      :in_progress
    end

    def check_for_fix_completion
      unless File.exist?(@response_file)
        debug_state = load_debug_state
        logger.info("Waiting for fixes to be applied...")
        output_fix_reminder(debug_state[:issues_found] || [])
        return :in_progress
      end

      check_for_user_response
    end

    def output_fix_reminder(issues)
      puts ""
      puts "CLAUDE_ACTION_REQUIRED: DEBUG_FIX"
      puts ""
      puts "=" * 60
      puts "FIX REQUIRED"
      puts "=" * 60
      puts ""
      puts "The following issues need to be fixed:"
      puts ""
      issues.each_with_index do |issue, idx|
        type = issue[:type] || issue["type"] || "unknown"
        desc = issue[:description] || issue["description"] || "No description"
        details = issue[:details] || issue["details"]
        puts "#{idx + 1}. [#{type}] #{desc}"
        puts "   Details: #{details}" if details
        puts ""
      end
      puts ""
      puts "Please fix these issues and save response to: #{@response_file}"
      puts ""
      puts "```json"
      puts "{"
      puts '  "status": "fixed",'
      puts '  "issues_found": [...same issues...],'
      puts '  "fixes_applied": ['
      puts '    {"file": "path/to/file", "description": "What was fixed"}'
      puts "  ]"
      puts "}"
      puts "```"
      puts ""
    end

    def load_debug_state
      return { status: "not_started" } unless File.exist?(@debug_log_file)

      JSON.parse(File.read(@debug_log_file), symbolize_names: true)
    rescue JSON::ParserError
      { status: "not_started" }
    end

    def save_debug_state(state)
      File.write(@debug_log_file, JSON.pretty_generate(state))
    end

    def cleanup_response_file
      File.delete(@response_file) if File.exist?(@response_file)
    end
  end
end

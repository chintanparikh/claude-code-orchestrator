# frozen_string_literal: true

require "timeout"

module Orchestrator
  class Claude
    attr_reader :model, :timeout, :logger

    def initialize(model: nil, timeout: nil)
      @model = model || Orchestrator.config.claude_model
      @timeout = timeout || Orchestrator.config.claude_timeout
      @logger = Orchestrator.logger
    end

    # Call Claude with a skill prefix
    def call_with_skill(prompt, skill:, output_file: nil, timeout: nil, model: nil)
      skill_prompt = "/#{skill}\n\n#{prompt}"
      call(skill_prompt, output_file: output_file, timeout: timeout, model: model)
    end

    # Call Claude CLI and return the response
    # @param images [Array<Hash>] Optional array of images with :path keys
    # @param explore [Boolean] Enable read-only exploration tools (Glob, Grep, Read)
    # @param allowed_tools [Array<String>] Specific tools to allow (overrides explore)
    def call(prompt, output_file: nil, timeout: nil, model: nil, images: [], explore: false, allowed_tools: nil)
      timeout ||= @timeout
      use_model = model || @model
      output_file ||= File.join(Orchestrator.config.logs_dir, "claude_response_#{Time.now.to_i}.txt")
      call_start = Time.now

      mode_desc = if allowed_tools
                    "tools: #{allowed_tools.join(',')}"
                  elsif explore
                    "explore mode"
                  elsif images.any?
                    "#{images.count} images"
                  else
                    "no tools"
                  end
      logger.claude("Calling Claude (model: #{use_model}, #{mode_desc}, timeout: #{timeout}s)...")

      # Show that we're waiting
      print_progress = Thread.new do
        elapsed = 0
        loop do
          sleep 5
          elapsed += 5
          print "\r    ⏳ Waiting for Claude... #{elapsed}s elapsed"
          $stdout.flush
        end
      end

      # Build command based on mode
      cmd = ["claude", "--model", use_model, "--print", "--dangerously-skip-permissions"]

      if allowed_tools
        # Explicit tool list provided
        cmd += ["--allowedTools", allowed_tools.join(",")]
      elsif explore
        # Exploration mode - read-only tools for codebase understanding
        cmd += ["--allowedTools", "Read,Glob,Grep"]
      elsif images.any?
        # Image mode - need Read to view images
        cmd += ["--allowedTools", "Read"]
      else
        # No tools - pure text generation
        cmd += ["--tools", ""]
      end

      # If we have images, prepend instructions to view them
      if images.any?
        image_instructions = build_image_instructions(images)
        prompt = "#{image_instructions}\n\n#{prompt}"
      end

      stdout_str = "".dup.force_encoding("UTF-8")
      stderr_str = "".dup.force_encoding("UTF-8")

      begin
        Open3.popen3(*cmd) do |stdin, stdout, stderr, wait_thr|
          # Set encoding on streams
          stdout.set_encoding("UTF-8")
          stderr.set_encoding("UTF-8")

          # Write prompt to stdin
          stdin.write(prompt)
          stdin.close

          # Read with timeout using select
          start_time = Time.now
          while Time.now - start_time < timeout
            ready = IO.select([stdout, stderr], nil, nil, 1)
            if ready
              ready[0].each do |io|
                begin
                  data = io.read_nonblock(8192)
                  # Force UTF-8 encoding and replace invalid chars
                  data = data.force_encoding("UTF-8")
                  data = data.encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
                  if io == stdout
                    stdout_str << data
                  else
                    stderr_str << data
                  end
                rescue IO::WaitReadable
                  # Continue
                rescue EOFError
                  # Stream closed
                end
              end
            end

            # Check if process finished
            break unless wait_thr.alive?
          end

          # Check if we timed out
          if wait_thr.alive?
            Process.kill("TERM", wait_thr.pid)
            print_progress.kill if print_progress&.alive?
            print "\r" + " " * 50 + "\r"
            logger.error("Claude call timed out after #{timeout}s")
            raise ClaudeError, "Claude call timed out"
          end

          exit_status = wait_thr.value.exitstatus
          if exit_status != 0 && stdout_str.strip.empty?
            print_progress.kill if print_progress&.alive?
            print "\r" + " " * 50 + "\r"
            logger.error("Claude call failed (exit #{exit_status}): #{stderr_str}")
            raise ClaudeError, "Claude call failed: #{stderr_str}"
          end
        end
      rescue Errno::ENOENT
        print_progress.kill if print_progress&.alive?
        print "\r" + " " * 50 + "\r"
        logger.error("Claude CLI not found")
        raise ClaudeError, "Claude CLI not found"
      end

      # Stop progress indicator
      print_progress.kill if print_progress.alive?
      print "\r" + " " * 50 + "\r"  # Clear the progress line
      $stdout.flush

      call_elapsed = Time.now - call_start
      logger.claude("Claude responded in #{call_elapsed.round(1)}s (#{stdout_str.length} chars)")

      # Save response to file
      File.write(output_file, stdout_str)
      logger.detail("Response saved to: #{output_file}")

      stdout_str
    end

    # Call Claude and extract JSON from the response
    def call_json(prompt, output_file: nil, timeout: nil)
      response = call(prompt, output_file: output_file, timeout: timeout)
      extract_json(response)
    end

    # Build instructions for Claude to view images via Read tool
    def build_image_instructions(images)
      return "" if images.empty?

      instructions = ["IMPORTANT: Reference images/screenshots have been provided. Please READ and ANALYZE these images before proceeding:"]
      instructions << ""

      images.each_with_index do |img, idx|
        path = img[:path] || img["path"]
        name = img[:name] || img["name"] || File.basename(path)
        instructions << "#{idx + 1}. #{name}"
        instructions << "   Path: #{path}"
        instructions << "   Use the Read tool to view this image."
        instructions << ""
      end

      instructions << "After viewing ALL images, use them as reference for:"
      instructions << "- Visual design and layout"
      instructions << "- UI component structure"
      instructions << "- User interaction patterns"
      instructions << "- Styling decisions"
      instructions << ""
      instructions << "---"

      instructions.join("\n")
    end

    # Extract JSON from markdown code blocks or raw JSON
    def extract_json(text)
      # Try to find JSON in markdown code block
      if text =~ /```json\s*(.*?)\s*```/m
        json_str = ::Regexp.last_match(1)
      elsif text =~ /```\s*(.*?)\s*```/m
        json_str = ::Regexp.last_match(1)
      else
        # Assume the whole response is JSON
        json_str = text
      end

      JSON.parse(json_str.strip)
    rescue JSON::ParserError => e
      logger.error("Failed to parse JSON from Claude response: #{e.message}")
      raise ClaudeError, "Invalid JSON in Claude response"
    end

    # Generate an implementation plan using the planning model (Opus)
    def generate_implementation_plan(task:, context:, workspace:)
      workspace_abs = File.expand_path(workspace)

      prompt = <<~PROMPT
        You are a senior software architect. Create a detailed implementation plan for this task.

        WORKSPACE: #{workspace_abs}
        TASK: #{task}
        CONTEXT: #{context}

        Create a step-by-step implementation plan that includes:
        1. Files to create/modify (with exact paths)
        2. Key code patterns and structures to use
        3. Important implementation details
        4. Edge cases to handle
        5. Integration points with existing code

        Be SPECIFIC and DETAILED - another developer will implement this plan.
        Include code snippets for complex logic.

        Format as a numbered list of implementation steps.
      PROMPT

      planning_model = Orchestrator.config.planning_model
      logger.claude("Creating implementation plan (model: #{planning_model})...")
      call(prompt, timeout: 240, model: planning_model)
    end

    # Generate code for a specific task
    # Uses hybrid approach: Opus for planning, Sonnet for implementation (if enabled)
    # Optionally uses skills for specific layers (e.g., frontend-design for React)
    def generate_code(task:, context:, guidelines: nil, layer: nil, workspace: nil, skill: nil)
      guidelines_section = guidelines ? "\n\nGUIDELINES:\n#{guidelines}" : ""
      workspace ||= Orchestrator.config.workspace
      workspace_abs = File.expand_path(workspace)
      config = Orchestrator.config

      # Hybrid mode: Opus plans, Sonnet implements
      implementation_plan = ""
      if config.use_hybrid_coding
        implementation_plan = generate_implementation_plan(
          task: task,
          context: context,
          workspace: workspace
        )
        implementation_plan = "\n\nIMPLEMENTATION PLAN (follow this closely):\n#{implementation_plan}"
      end

      convention_rules = <<~CONVENTIONS
        CRITICAL CONVENTIONS (MUST FOLLOW):

        1. WORKSPACE:
           - All files and commands are relative to: #{workspace_abs}
           - ALL bash commands run in this directory automatically
           - Use RELATIVE paths in bash commands (e.g., just `rails generate...`, NOT `cd /path && rails...`)
           - File paths in ```filepath:``` blocks should be relative (e.g., `app/models/user.rb`)

        2. MIGRATIONS:
           - NEVER create migration files directly with ```filepath:db/migrate/...```
           - ALWAYS use Rails generators in bash blocks:
             ```bash
             rails generate migration CreateTableName column:type column:type
             ```
           - This ensures unique timestamps and prevents conflicts
           - Do NOT use cd commands - commands run in the workspace automatically

        3. GRAPHQL DIRECTORIES (PLURAL, NOT SINGULAR):
           - Input types: app/graphql/types/inputs/ (NOT input/)
           - Mutations: app/graphql/mutations/ (NOT mutation/)
           - Queries: app/graphql/queries/ (NOT query/)

        4. FILE STRUCTURE:
           - Check existing patterns before creating new directories
           - Follow the exact casing and naming of existing files
      CONVENTIONS

      prompt = <<~PROMPT
        You are an expert software developer. Generate code for the following task.

        WORKSPACE: #{workspace_abs}
        (All commands and file paths are relative to this directory)

        #{convention_rules}

        TASK:
        #{task}

        CONTEXT:
        #{context}
        #{guidelines_section}
        #{implementation_plan}

        REQUIREMENTS:
        - Generate production-quality code
        - Follow best practices for the language/framework
        - Include proper error handling
        - Add comments only where the logic isn't self-evident
        - FOLLOW THE CRITICAL CONVENTIONS ABOVE
        - Use RELATIVE paths only, no cd commands needed

        Return code in these formats:

        For shell commands (migrations, etc):
        ```bash
        command here
        ```

        For file creation:
        ```filepath:relative/path/to/file.ext
        // code here
        ```
      PROMPT

      coding_model = config.coding_model

      # Use skill if provided (e.g., frontend-design for React components)
      if skill
        logger.claude("Generating code with skill '#{skill}' (model: #{coding_model})...")
        call_with_skill(prompt, skill: skill, timeout: 300, model: coding_model)
      else
        logger.claude("Generating code (model: #{coding_model})...")
        call(prompt, timeout: 300, model: coding_model)
      end
    end

    # Analyze test failures and suggest fixes (uses planning model for analysis)
    def analyze_failures(test_output:, workspace:)
      prompt = <<~PROMPT
        Analyze these test failures and provide specific fixes.

        TEST OUTPUT:
        #{test_output}

        WORKSPACE: #{workspace}

        Provide specific file edits to fix the failing tests.
        Focus on the most critical failures first.

        Return fixes as executable shell commands or file edits in this format:
        ```bash
        # Fix description
        command here
        ```

        Or for file edits:
        ```edit:/path/to/file
        OLD:
        original code
        NEW:
        fixed code
        ```
      PROMPT

      planning_model = Orchestrator.config.planning_model
      logger.claude("Analyzing failures (model: #{planning_model})...")
      call(prompt, timeout: 180, model: planning_model)
    end

    # Call Claude with specific MCP tools enabled
    def call_with_tools(prompt, tools: [], timeout: nil)
      timeout ||= @timeout

      logger.claude("Calling Claude with MCP tools: #{tools.join(", ")}")

      # Build tool allowlist for Claude CLI
      tools_arg = tools.empty? ? "" : "--allowedTools #{tools.join(",")}"

      cmd = "claude --model #{@model} --print #{tools_arg}"

      stdout, stderr, status = nil
      begin
        Timeout.timeout(timeout) do
          stdout, stderr, status = Open3.capture3(cmd, stdin_data: prompt)
        end
      rescue Timeout::Error
        logger.error("Claude MCP call timed out after #{timeout}s")
        raise ClaudeError, "Claude MCP call timed out"
      end

      unless status.success?
        logger.error("Claude MCP call failed: #{stderr}")
        raise ClaudeError, "Claude MCP call failed: #{stderr}"
      end

      stdout
    end

    # Run browser-based QA using Claude Code's Playwright MCP
    def browser_qa(feature:, base_url: "http://localhost:3000")
      tools = [
        "mcp__playwright__browser_navigate",
        "mcp__playwright__browser_screenshot",
        "mcp__playwright__browser_click",
        "mcp__playwright__browser_type",
        "mcp__playwright__browser_select_option",
        "mcp__playwright__browser_wait_for"
      ]

      prompt = <<~PROMPT
        You are testing the feature: #{feature["name"]}

        BASE URL: #{base_url}

        FEATURE DETAILS:
        #{JSON.pretty_generate(feature)}

        Using the Playwright browser tools, please:

        1. Navigate to the appropriate page for this feature
        2. Execute the test steps defined in the feature
        3. Verify each success criterion
        4. Take screenshots at important checkpoints

        TEST STEPS:
        #{(feature["test_steps"] || []).map.with_index { |s, i| "#{i + 1}. #{s["action"]}: #{s.to_json}" }.join("\n")}

        SUCCESS CRITERIA:
        #{(feature["success_criteria"] || []).map.with_index { |c, i| "#{i + 1}. #{c}" }.join("\n")}

        For each step:
        - Execute the action
        - Verify it succeeded
        - If it fails, capture what went wrong

        At the end, report:
        - OVERALL: PASS or FAIL
        - List of any failures with details
        - Suggested fixes if applicable
      PROMPT

      call_with_tools(prompt, tools: tools, timeout: 300)
    end
  end
end

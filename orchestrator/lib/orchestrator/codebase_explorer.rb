# frozen_string_literal: true

module Orchestrator
  # Explores a codebase using Claude with read-only tools (Glob, Grep, Read)
  # Returns focused, relevant context for a given goal
  # This is faster than sending massive static context dumps
  class CodebaseExplorer
    MAX_EXPLORATION_TIME = 180 # seconds - exploration with tools takes time
    MAX_SUMMARY_LENGTH = 15_000 # chars - keep it focused

    attr_reader :workspace, :claude, :logger, :config

    def initialize(workspace: nil, config: nil)
      @config = config || Orchestrator.config
      @workspace = workspace || @config.workspace
      @workspace = File.expand_path(@workspace) if @workspace
      @claude = Claude.new(timeout: MAX_EXPLORATION_TIME)
      @logger = Orchestrator.logger
    end

    # Explore the codebase for a specific goal/task
    # Returns a focused summary of relevant code, patterns, and structure
    def explore_for_goal(goal, context_hints: [])
      logger.info("Exploring codebase for goal...")
      start_time = Time.now

      prompt = build_exploration_prompt(goal, context_hints)

      # Use Sonnet for exploration (faster) with read-only tools
      response = @claude.call(
        prompt,
        model: "sonnet",
        explore: true,
        timeout: MAX_EXPLORATION_TIME
      )

      duration = Time.now - start_time
      summary = truncate_summary(response)

      logger.ok("Exploration complete (#{duration.round(1)}s, #{summary.length} chars)")

      {
        summary: summary,
        duration: duration,
        workspace: @workspace
      }
    end

    # Quick exploration focused on specific aspects
    # Useful for targeted questions about auth, database, UI, etc.
    def explore_aspect(aspect, goal: nil)
      logger.detail("Exploring aspect: #{aspect}...")

      prompt = build_aspect_prompt(aspect, goal)

      response = @claude.call(
        prompt,
        model: "sonnet",
        explore: true,
        timeout: 60
      )

      truncate_summary(response, max_length: 5000)
    end

    # Explore multiple aspects in parallel
    def explore_aspects_parallel(aspects, goal: nil)
      results = {}
      threads = aspects.map do |aspect|
        Thread.new(aspect) do |a|
          results[a] = explore_aspect(a, goal: goal)
        end
      end
      threads.each(&:join)
      results
    end

    private

    def build_exploration_prompt(goal, context_hints)
      hints_section = if context_hints.any?
                        "HINTS - Pay special attention to:\n#{context_hints.map { |h| "- #{h}" }.join("\n")}\n\n"
                      else
                        ""
                      end

      <<~PROMPT
        You are quickly exploring a codebase to understand what's relevant for a goal.
        Be FAST - do minimal tool calls, just enough to understand the codebase.

        WORKSPACE: #{@workspace}

        GOAL:
        #{goal}

        #{hints_section}QUICK EXPLORATION (do these steps in order, STOP after each section):

        1. ONE Glob call: `**/{schema.rb,package.json,Gemfile,schema.prisma}` to find config files
        2. ONE Glob call: `app/models/*.rb` or `src/models/*` to list models
        3. Read the schema file (db/schema.rb or similar) - just the first 200 lines
        4. ONE Grep for a key term from the goal to find relevant code
        5. Read 1-2 relevant files found from grep (just first 100 lines each)

        STOP EXPLORING after 5-6 tool calls. Don't read every file.

        OUTPUT FORMAT (keep under 8000 chars total):

        ## Tech Stack
        One line: e.g., "Rails 7 + React + GraphQL + PostgreSQL"

        ## Database Schema (relevant tables only)
        - table_name: key columns

        ## Existing Patterns (2-3 examples max)
        Show ONE short code snippet per pattern (under 15 lines)

        ## Files to Modify
        - path/to/file.rb: what needs to change

        CRITICAL: Be brief. This summary feeds into another prompt. Less is more.
      PROMPT
    end

    def build_aspect_prompt(aspect, goal)
      goal_context = goal ? "\nGOAL CONTEXT: #{goal}\n" : ""

      prompts = {
        "auth" => <<~PROMPT,
          Explore AUTHENTICATION and AUTHORIZATION in this codebase.
          #{goal_context}
          WORKSPACE: #{@workspace}

          Find and summarize:
          1. How users are authenticated (Devise, JWT, custom?)
          2. How authorization/permissions work
          3. Relevant files: user models, auth controllers, middleware
          4. Any role-based access control

          Use Glob/Grep/Read to find this info. Keep summary under 3000 chars.
        PROMPT

        "database" => <<~PROMPT,
          Explore the DATABASE SCHEMA in this codebase.
          #{goal_context}
          WORKSPACE: #{@workspace}

          Find and summarize:
          1. Database type (PostgreSQL, MySQL, etc.)
          2. Key tables and their relationships
          3. Schema file location and contents
          4. Migration patterns used

          Use Glob/Grep/Read to find this info. Keep summary under 3000 chars.
        PROMPT

        "api" => <<~PROMPT,
          Explore the API LAYER in this codebase.
          #{goal_context}
          WORKSPACE: #{@workspace}

          Find and summarize:
          1. API style (REST, GraphQL, gRPC?)
          2. Endpoint structure and patterns
          3. Request/response formats
          4. Example endpoints relevant to the goal

          Use Glob/Grep/Read to find this info. Keep summary under 3000 chars.
        PROMPT

        "frontend" => <<~PROMPT,
          Explore the FRONTEND CODE in this codebase.
          #{goal_context}
          WORKSPACE: #{@workspace}

          Find and summarize:
          1. Framework used (React, Vue, etc.)
          2. Component structure and patterns
          3. State management approach
          4. Styling approach (Tailwind, CSS modules, etc.)
          5. Key components relevant to the goal

          Use Glob/Grep/Read to find this info. Keep summary under 3000 chars.
        PROMPT

        "testing" => <<~PROMPT,
          Explore the TESTING SETUP in this codebase.
          #{goal_context}
          WORKSPACE: #{@workspace}

          Find and summarize:
          1. Test frameworks used (RSpec, Jest, etc.)
          2. Test file locations and naming patterns
          3. Example test patterns to follow
          4. Test helpers and factories

          Use Glob/Grep/Read to find this info. Keep summary under 3000 chars.
        PROMPT
      }

      prompts[aspect] || <<~PROMPT
        Explore #{aspect.upcase} in this codebase.
        #{goal_context}
        WORKSPACE: #{@workspace}

        Find and summarize everything related to "#{aspect}".
        Use Glob/Grep/Read to find relevant files and patterns.
        Keep summary under 3000 chars.
      PROMPT
    end

    def truncate_summary(text, max_length: MAX_SUMMARY_LENGTH)
      return text if text.length <= max_length

      # Try to truncate at a section boundary
      truncated = text[0...max_length]
      last_section = truncated.rindex(/\n## /)

      if last_section && last_section > max_length * 0.7
        truncated = truncated[0...last_section]
      end

      truncated + "\n\n[Exploration truncated for length...]"
    end
  end
end

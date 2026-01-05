# frozen_string_literal: true

require "json"
require "digest"

module Orchestrator
  # Interviews the user about their plan before feature decomposition
  # Asks deep, non-obvious questions about:
  # - Technical implementation details
  # - UI/UX considerations
  # - Concerns and edge cases
  # - Tradeoffs and alternatives
  #
  # Supports two modes:
  # 1. Interactive (terminal) - uses stdin/stdout
  # 2. File-based (Claude Code) - writes questions to file, reads answers from file
  class Interviewer
    MAX_ROUNDS = 5  # Fewer rounds since we ask more questions per round
    MAX_CONTEXT_ANSWER_BATCH = 10  # Process questions in batches for context answering

    attr_reader :claude, :logger, :config, :plan, :answers, :context_loader, :full_context, :context_index, :exploration_summary

    def initialize(plan_file: nil, mode: :file, config: nil)
      @claude = Claude.new(timeout: 300)
      @logger = Orchestrator.logger
      @config = config || Orchestrator.config
      @context_loader = ContextLoader.new
      @codebase_explorer = CodebaseExplorer.new(workspace: @config.workspace, config: @config)
      @answers = []
      @interview_complete = false
      @mode = mode  # :interactive or :file
      @exploration_summary = nil  # Cached exploration result

      # File paths for file-based mode (use memory_dir for instance isolation)
      @questions_file = File.join(@config.memory_dir, "interview_questions.json")
      @answers_file = File.join(@config.memory_dir, "interview_answers.json")
      @status_file = File.join(@config.memory_dir, "interview_status.json")
      @questions_history_file = File.join(@config.memory_dir, "interview_questions_history.json")
      @exploration_cache_file = File.join(@config.memory_dir, "exploration_cache.json")
      @all_questions_asked = []  # Track all questions ever asked to prevent duplicates

      # Load workspace context (lightweight - structure only)
      load_all_context(plan_file)

      # Index reference context instead of loading everything
      # This creates summaries and allows on-demand retrieval
      @context_index = index_reference_context
    end

    # Check if we already have interview answers
    def has_answers?
      return true if @answers.any?

      # Check if answers file exists and has content
      if File.exist?(@answers_file)
        data = JSON.parse(File.read(@answers_file))
        # Handle both formats: array of answers or { answers: [...] }
        answers_array = data.is_a?(Array) ? data : (data["answers"] || [])
        return answers_array.any?
      end

      false
    rescue StandardError
      false
    end

    # Generate questions for the next round (called by Claude Code)
    def generate_next_questions
      # Load any existing answers and question history
      load_answers_from_file
      load_questions_history

      # Calculate round based on question history
      round = calculate_current_round

      if round > MAX_ROUNDS
        finalize_interview
        return { status: "complete", message: "Interview complete" }
      end

      questions = generate_questions(round)

      # Deduplicate questions against history
      questions = deduplicate_questions(questions)

      if questions.empty? || questions.first&.dig("done")
        finalize_interview
        return { status: "complete", message: questions.first&.dig("reason") || "Interview complete" }
      end

      # Filter questions - auto-answer those that can be determined from context
      filtered_result = filter_questions_with_context(questions)
      auto_answered = filtered_result[:auto_answered]
      remaining_questions = filtered_result[:remaining]

      # Save auto-answered questions as if user answered them
      if auto_answered.any?
        logger.info("Auto-answered #{auto_answered.count} questions from context")
        auto_answered.each do |qa|
          @answers << {
            question: qa[:question],
            category: qa[:category],
            answer: qa[:answer],
            context: qa[:reasoning],
            auto_answered: true
          }
        end
        # Save answers file with auto-answered questions
        save_answers_to_file
      end

      # If all questions were auto-answered, generate next round or complete
      if remaining_questions.empty?
        logger.ok("All questions answered from context!")
        if round >= MAX_ROUNDS || auto_answered.empty?
          finalize_interview
          return { status: "complete", message: "All questions answered from context" }
        else
          # Recursively generate next round
          return generate_next_questions
        end
      end

      # Save remaining questions to file and add to history
      save_questions(remaining_questions, round)
      add_questions_to_history(remaining_questions, round)

      {
        status: "questions",
        round: round,
        questions: remaining_questions,
        auto_answered_count: auto_answered.count,
        total_questions_asked: @all_questions_asked.count,
        context_summary: context_summary
      }
    end

    # Save user's answers (called by Claude Code after getting responses)
    def save_answers(new_answers)
      load_answers_from_file

      new_answers.each do |qa|
        @answers << {
          question: qa["question"],
          category: qa["category"],
          answer: qa["answer"],
          context: qa["context"]
        }
      end

      File.write(@answers_file, JSON.pretty_generate(@answers))
      logger.ok("Saved #{new_answers.count} answers")
    end

    # Finalize the interview and generate spec
    def finalize_interview
      load_answers_from_file
      spec = generate_spec
      save_spec(spec)

      # Update status
      File.write(@status_file, JSON.pretty_generate({
        status: "complete",
        answers_count: @answers.count,
        spec_file: File.join(@config.memory_dir, "spec.md"),
        timestamp: Time.now.iso8601
      }))

      logger.ok("Interview complete! Spec saved.")
      spec
    end

    # Run the interview process (interactive mode for terminal use)
    def run
      if @mode == :file
        return run_file_mode
      end

      run_interactive_mode
    end

    def run_file_mode
      logger.banner("PROJECT INTERVIEW (File Mode)")
      logger.info("Questions will be written to: #{@questions_file}")
      logger.info("Provide answers in: #{@answers_file}")
      logger.info("")

      display_loaded_context

      # Run exploration before generating questions (if not cached)
      ensure_exploration_complete

      # Generate first round of questions
      result = generate_next_questions
      logger.info("Generated #{result[:questions]&.count || 0} questions")
      logger.info("Waiting for answers...")

      result
    end

    # Run codebase exploration and cache results
    def ensure_exploration_complete
      # Check cache first
      if File.exist?(@exploration_cache_file)
        cache = JSON.parse(File.read(@exploration_cache_file))
        if cache["workspace"] == @config.workspace && cache["goal_hash"] == goal_hash
          logger.info("Using cached codebase exploration")
          @exploration_summary = cache["summary"]
          return
        end
      end

      # Run exploration
      logger.info("Running codebase exploration (Sonnet with Glob/Grep/Read)...")
      result = @codebase_explorer.explore_for_goal(@plan, context_hints: exploration_hints)
      @exploration_summary = result[:summary]

      # Cache the result
      cache_data = {
        workspace: @config.workspace,
        goal_hash: goal_hash,
        summary: @exploration_summary,
        duration: result[:duration],
        cached_at: Time.now.iso8601
      }
      File.write(@exploration_cache_file, JSON.pretty_generate(cache_data))
      logger.ok("Exploration cached for future runs")
    end

    # Generate hints for exploration based on the goal
    def exploration_hints
      hints = []

      # Extract key terms from the goal
      goal_lower = @plan.downcase

      hints << "authentication and user management" if goal_lower.match?(/auth|login|user|session/)
      hints << "API integration and external services" if goal_lower.match?(/api|integration|sync|external/)
      hints << "database schema and models" if goal_lower.match?(/database|model|table|schema/)
      hints << "GraphQL types and mutations" if goal_lower.match?(/graphql|mutation|query|type/)
      hints << "React components and UI" if goal_lower.match?(/component|ui|frontend|react/)
      hints << "file upload and document handling" if goal_lower.match?(/upload|file|document|pdf/)

      hints
    end

    def goal_hash
      Digest::MD5.hexdigest(@plan.to_s)[0..8]
    end

    def run_interactive_mode
      logger.banner("PROJECT INTERVIEW")
      logger.info("I've analyzed your project context. Now I'll ask questions to clarify details.")
      logger.info("")

      # Load any existing history
      load_answers_from_file
      load_questions_history

      # Show what we've loaded
      display_loaded_context

      # Run exploration before generating questions (if not cached)
      ensure_exploration_complete

      round = calculate_current_round
      while round <= MAX_ROUNDS && !@interview_complete
        logger.info("--- Round #{round} ---")

        questions = generate_questions(round)
        questions = deduplicate_questions(questions)
        break if questions.empty? || questions.first&.dig("done")

        # Add to history before asking
        add_questions_to_history(questions, round)

        ask_questions_interactive(questions)
        round = calculate_current_round
      end

      # Generate the enhanced spec
      spec = generate_spec
      save_spec(spec)

      logger.ok("Interview complete! Enhanced spec saved.")
      spec
    end

    def context_summary
      {
        plan_length: @plan&.length || 0,
        has_schema: !@full_context[:schema].nil?,
        models_count: @full_context[:existing_models]&.count || 0,
        graphql_count: @full_context[:existing_graphql]&.count || 0,
        components_count: @full_context[:existing_components]&.count || 0,
        answers_so_far: @answers.count
      }
    end

    private

    # Index reference context instead of loading everything upfront
    # Returns the context index summary (lightweight)
    def index_reference_context
      logger.info("Indexing reference context...")

      # Use ContextLoader's indexer to build summaries
      @context_loader.ensure_context_indexed

      # Get the index (metadata only, not full content)
      index = @context_loader.context_indexer.load_index

      if index
        context_count = index.dig("context", "files")&.count || 0
        reference_count = index.dig("reference", "files")&.count || 0

        if context_count > 0 || reference_count > 0
          logger.ok("Indexed #{context_count} context files, #{reference_count} reference files")
          categories = (index.dig("reference", "categories")&.keys || []).join(", ")
          logger.detail("Reference categories: #{categories}") if categories.length > 0
        else
          logger.info("No context or reference files to index")
        end
      else
        logger.info("No context indexed")
      end

      index
    end

    # Get summary of indexed context for prompts (lightweight)
    def context_index_summary
      return "No reference context indexed" unless @context_index

      @context_loader.context_indexer.get_context_summary
    end

    # Fetch specific context files relevant to a question
    def fetch_relevant_context(question, limit: 5)
      return "" unless @context_index

      # Extract key terms from question
      key_terms = question.downcase.scan(/\b(auth|graphql|api|database|model|component|sync|mutation|query|service)\b/).flatten.uniq
      search_query = key_terms.any? ? key_terms.join(" ") : question.split.take(5).join(" ")

      results = @context_loader.search_context(search_query, limit: limit)

      # If we found relevant files, read the top ones
      if results.is_a?(String) && !results.include?("No context files found")
        # Parse results and read top files
        files_to_read = results.scan(/- ([^\s]+)/).flatten.take(3)
        content_parts = files_to_read.map do |path|
          @context_loader.read_context_file(path)
        end
        content_parts.join("\n\n")
      else
        ""
      end
    end

    # Filter questions that can be auto-answered from context
    def filter_questions_with_context(questions)
      # Check if we have any reference files to use for auto-answering
      has_reference = @context_index&.dig("reference", "files")&.any?
      return { auto_answered: [], remaining: questions } unless has_reference

      logger.info("Analyzing #{questions.count} questions against reference context...")

      auto_answered = []
      remaining = []

      # Process in batches to avoid overwhelming Claude
      questions.each_slice(MAX_CONTEXT_ANSWER_BATCH) do |batch|
        batch_results = analyze_questions_batch(batch)

        batch_results.each do |result|
          if result[:can_answer]
            auto_answered << result
            logger.detail("  ✓ Auto-answered: #{result[:question][0, 60]}...")
          else
            remaining << questions.find { |q| q["id"] == result[:id] }
            logger.detail("  ? Needs user input: #{result[:question][0, 60]}...")
          end
        end
      end

      { auto_answered: auto_answered, remaining: remaining.compact }
    end

    # Analyze a batch of questions to see if they can be answered from context
    def analyze_questions_batch(questions)
      # Fetch relevant context for this batch of questions on-demand
      # Instead of loading everything, we search and retrieve only what's relevant
      question_texts = questions.map { |q| q["question"] }.join(" ")
      relevant_context = fetch_relevant_context(question_texts, limit: 8)

      # If no relevant context found, skip auto-answering
      if relevant_context.empty?
        logger.detail("No relevant context found for question batch")
        return questions.map { |q| { id: q["id"], question: q["question"], can_answer: false, reason: "No relevant context" } }
      end

      prompt = <<~PROMPT
        You are analyzing interview questions to determine if they can be CONFIDENTLY answered
        by examining the reference codebase provided below.

        RELEVANT REFERENCE CONTEXT (retrieved based on question topics):
        #{relevant_context[0, 60_000]}

        EXISTING WORKSPACE CONTEXT:
        #{format_workspace_context[0, 15_000]}

        QUESTIONS TO ANALYZE:
        #{questions.map { |q| "#{q["id"]}: #{q["question"]}" }.join("\n")}

        For EACH question, determine:
        1. Can this be CONFIDENTLY answered by looking at the reference codebase?
        2. If YES, provide the answer based on what you see in the code
        3. If NO, explain why user input is needed (e.g., preference, business decision, not in code)

        RULES FOR AUTO-ANSWERING:
        - Only answer if the code CLEARLY shows the answer (e.g., "What auth library?" → look at Gemfile/package.json)
        - Don't answer preference questions (e.g., "Should we use X or Y approach?")
        - Don't answer questions about priorities or timelines
        - Don't answer questions about business requirements not visible in code
        - DO answer questions about technical patterns visible in the reference code
        - DO answer questions about libraries, configurations, and architectures in the code

        Return JSON array:
        ```json
        [
          {
            "id": "q1",
            "question": "original question text",
            "can_answer": true,
            "answer": "The reference codebase uses X because [evidence from code]",
            "reasoning": "Found in file X at line Y...",
            "category": "technical"
          },
          {
            "id": "q2",
            "question": "original question text",
            "can_answer": false,
            "reason": "This is a preference/business decision not determinable from code"
          }
        ]
        ```
      PROMPT

      response = @claude.call(prompt, timeout: 120)
      parse_context_analysis(response, questions)
    rescue StandardError => e
      logger.warn("Failed to analyze questions batch: #{e.message}")
      # On failure, mark all as needing user input
      questions.map { |q| { id: q["id"], question: q["question"], can_answer: false, reason: "Analysis failed" } }
    end

    # Parse Claude's analysis of questions
    def parse_context_analysis(response, original_questions)
      json_match = response.match(/```json\s*(.*?)\s*```/m)
      json_str = json_match ? json_match[1] : response

      results = JSON.parse(json_str.strip)

      # Ensure we have results for all questions
      original_questions.map do |q|
        result = results.find { |r| r["id"] == q["id"] }
        if result
          {
            id: result["id"],
            question: q["question"],
            category: q["category"],
            can_answer: result["can_answer"] == true,
            answer: result["answer"],
            reasoning: result["reasoning"] || result["reason"]
          }
        else
          { id: q["id"], question: q["question"], category: q["category"], can_answer: false, reason: "Not analyzed" }
        end
      end
    rescue JSON::ParserError => e
      logger.warn("Failed to parse context analysis JSON: #{e.message}")
      original_questions.map { |q| { id: q["id"], question: q["question"], can_answer: false, reason: "Parse failed" } }
    end

    # Format workspace context for analysis
    def format_workspace_context
      parts = []
      parts << "Schema:\n#{@full_context[:schema][0, 5000]}" if @full_context[:schema]
      parts << "Models: #{format_models}"
      parts << "GraphQL: #{format_graphql}"
      parts.join("\n\n")
    end

    # Save answers to file
    def save_answers_to_file
      data = {
        round: 1,
        answers: @answers.map do |a|
          {
            id: a[:id] || "auto_#{@answers.index(a)}",
            question: a[:question],
            category: a[:category],
            answer: a[:answer],
            context: a[:context],
            auto_answered: a[:auto_answered] || false
          }
        end,
        answered_at: Time.now.iso8601
      }
      File.write(@answers_file, JSON.pretty_generate(data))
    end

    def load_all_context(plan_file)
      logger.info("Loading project context...")

      # Load the goal/plan file
      @plan = load_plan(plan_file)

      # Load workspace context using ContextLoader
      @full_context = {
        plan: @plan,
        guidelines: load_guidelines,
        schema: load_schema,
        existing_models: discover_models,
        existing_graphql: discover_graphql,
        existing_components: discover_components,
        workspace_structure: discover_structure
      }

      logger.ok("Context loaded successfully")
    end

    def display_loaded_context
      puts ""
      puts Orchestrator.pastel.cyan("━" * 70)
      puts Orchestrator.pastel.white.bold("LOADED CONTEXT:")
      puts ""

      puts "  Plan/Goal: #{@plan.length} characters" if @plan && !@plan.empty?
      puts "  Guidelines: #{@full_context[:guidelines]&.length || 0} characters"
      puts "  Database Schema: #{@full_context[:schema] ? 'Found' : 'Not found'}"
      puts "  Existing Models: #{@full_context[:existing_models]&.count || 0}"
      puts "  GraphQL Types: #{@full_context[:existing_graphql]&.count || 0}"
      puts "  React Components: #{@full_context[:existing_components]&.count || 0}"

      if @context_index
        context_files = @context_index.dig("context", "files")&.count || 0
        reference_files = @context_index.dig("reference", "files")&.count || 0
        codebases = @context_index.dig("reference", "codebases") || []

        if context_files > 0
          puts ""
          puts Orchestrator.pastel.green("  Context Files: #{context_files} (documents, images, specs)")
        end

        if reference_files > 0
          puts ""
          puts Orchestrator.pastel.green("  Reference Codebases:")
          codebases.each do |cb|
            puts Orchestrator.pastel.dim("    - #{cb["name"]}/: #{cb["file_count"]} files (#{cb["description"]})")
          end
        end

        if context_files > 0 || reference_files > 0
          puts Orchestrator.pastel.dim("  (Context retrieved on-demand for relevant questions)")
        end
      end

      puts ""
      puts Orchestrator.pastel.cyan("━" * 70)
      puts ""
    end

    def load_plan(plan_file)
      plan_file ||= @config.goal_file
      return "" unless plan_file && File.exist?(plan_file)

      content = File.read(plan_file)
      logger.detail("Loaded plan from: #{plan_file}")
      content
    end

    def load_guidelines
      @config.load_guidelines
    rescue StandardError
      nil
    end

    def load_schema
      # Look for schema files across tech stacks
      schema_patterns = [
        "db/schema.rb",           # Rails
        "prisma/schema.prisma",   # Prisma
        "**/schema.graphql",      # GraphQL SDL
        "models/**/*.py"          # Django models
      ]

      schema_patterns.each do |pattern|
        files = pattern.include?("*") ? Dir.glob(File.join(@config.workspace, pattern)) : [File.join(@config.workspace, pattern)]
        files.each do |schema_file|
          return File.read(schema_file) if File.exist?(schema_file)
        end
      end

      nil
    end

    def discover_models
      # Search for models/entities across tech stacks
      model_patterns = [
        "app/models/**/*.rb",        # Rails
        "src/models/**/*.{ts,js}",   # Node.js
        "src/entities/**/*.{ts,js}", # TypeORM
        "models/**/*.py",            # Django/Python
        "internal/models/**/*.go"    # Go
      ]

      models = model_patterns.flat_map do |pattern|
        Dir.glob(File.join(@config.workspace, pattern)).map do |f|
          {
            file: f.sub(@config.workspace + "/", ""),
            name: camelize(File.basename(f, File.extname(f)))
          }
        end
      end

      models.reject { |m| m[:name].match?(/^(ApplicationRecord|Base|Index)$/i) }
    end

    def camelize(str)
      str.split(/[-_]/).map(&:capitalize).join
    end

    def first_round_topics
      <<~TOPICS
        FIRST ROUND - Cover all these topic areas:
        1. DATA & SYNC: How data flows between local DB and external APIs, conflict resolution, sync timing
        2. AUTHENTICATION & AUTHORIZATION: User roles, permissions, who sees what data
        3. CORE WORKFLOWS: Main user journeys, step-by-step processes
        4. UI/UX: Key screens needed, navigation, mobile considerations
        5. DOCUMENTS: File uploads, document types, storage, processing
        6. NOTIFICATIONS: Email, in-app alerts, status updates
        7. INTEGRATIONS: Third-party services, APIs beyond the main one
        8. VALIDATION & BUSINESS RULES: Required fields, calculations, constraints
        9. ERROR HANDLING: What happens when things fail, retry logic
        10. REPORTING: Dashboards, exports, analytics needed
      TOPICS
    end

    def followup_round_topics
      <<~TOPICS
        FOLLOW-UP ROUND - Ask about:
        - Details on answers from previous rounds that need clarification
        - Edge cases and error scenarios
        - Specific implementation details
        - Anything that would block writing a complete spec

        If previous answers cover the basics well, you can return done=true.
      TOPICS
    end

    def discover_graphql
      # Search for GraphQL/API files across tech stacks
      graphql_patterns = [
        "app/graphql/**/*.rb",       # Rails graphql-ruby
        "src/graphql/**/*.{ts,js}",  # Node.js
        "**/*.graphql",              # GraphQL SDL files
        "api/**/*.{py,go}"           # Python/Go APIs
      ]

      graphql_patterns.flat_map do |pattern|
        Dir.glob(File.join(@config.workspace, pattern)).map do |f|
          f.sub(@config.workspace + "/", "")
        end
      end.uniq
    end

    def discover_components
      # Search for frontend components across frameworks
      component_patterns = [
        "app/javascript/components/**/*.{tsx,jsx}",   # Rails
        "src/components/**/*.{tsx,jsx,vue,svelte}",   # Node.js
        "components/**/*.{tsx,jsx,vue,svelte}",       # Various
        "pages/**/*.{tsx,jsx,vue,svelte}"             # Next.js/Nuxt pages
      ]

      component_patterns.flat_map do |pattern|
        Dir.glob(File.join(@config.workspace, pattern)).map do |f|
          f.sub(@config.workspace + "/", "")
        end
      end.uniq
    end

    def discover_structure
      return {} unless @config.workspace && File.directory?(@config.workspace)

      structure = {}
      ignore_patterns = %w[node_modules .git vendor tmp log coverage .bundle __pycache__]

      # Dynamically discover directories (no hardcoding)
      Dir.glob(File.join(@config.workspace, "**/*/"))
         .reject { |d| ignore_patterns.any? { |p| d.include?(p) } }
         .map { |d| d.sub(@config.workspace + "/", "").chomp("/") }
         .select { |d| d.count("/") <= 1 } # Max 2 levels deep
         .take(20)
         .each do |dir|
           full_path = File.join(@config.workspace, dir)
           structure[dir] = Dir.glob(File.join(full_path, "*")).count { |f| File.file?(f) }
         end

      structure
    end

    def generate_questions(round)
      # Use exploration summary if available (much smaller, more focused)
      codebase_context = if @exploration_summary && !@exploration_summary.empty?
                           <<~CONTEXT
                             ===== CODEBASE EXPLORATION (focused on your goal) =====
                             #{@exploration_summary}
                           CONTEXT
                         else
                           # Fallback to static context if no exploration
                           <<~CONTEXT
                             ===== EXISTING DATABASE SCHEMA =====
                             #{@full_context[:schema] || "No schema found - this may be a new project"}

                             ===== EXISTING MODELS =====
                             #{format_models}

                             ===== EXISTING GRAPHQL =====
                             #{format_graphql}

                             ===== EXISTING REACT COMPONENTS =====
                             #{format_components}

                             ===== WORKSPACE STRUCTURE =====
                             #{format_structure}
                           CONTEXT
                         end

      prompt = <<~PROMPT
        You are interviewing a user about their software project plan. Your goal is to ask
        deep, non-obvious questions that will uncover:

        - Hidden complexity and edge cases
        - Technical implementation details not specified
        - UI/UX decisions that need clarification
        - Potential concerns, risks, or blockers
        - Tradeoffs between different approaches
        - Integration points and dependencies
        - Data models and relationships
        - Error handling and failure modes
        - Performance and scalability considerations
        - Security and authorization requirements

        ===== PROJECT PLAN/GOAL =====
        #{@plan}

        #{codebase_context}

        ===== QUESTIONS ALREADY ASKED AND ANSWERED (TREAT AS SETTLED FACTS) =====
        #{format_previous_qa}

        ROUND: #{round} of #{MAX_ROUNDS}
        QUESTIONS ALREADY ANSWERED: #{@answers.count}

        YOUR TASK:
        Generate a THOROUGH set of questions to fully understand this project.
        Ask about EVERY topic area that needs clarification for implementation.
        Be comprehensive - it's better to ask more questions upfront than to make assumptions.

        CRITICAL RULES:
        1. NEVER ask about topics already covered above - those decisions are FINAL
        2. NEVER rephrase or re-ask previous questions
        3. Cover ALL 10 topic areas listed below
        4. Ask multiple questions per topic area if needed
        5. Include questions about edge cases, error handling, and non-obvious scenarios

        #{round == 1 ? first_round_topics : followup_round_topics}

        If you have enough information to write a comprehensive spec (ONLY after receiving answers), return:
        ```json
        [{"done": true, "reason": "Have enough information covering: X, Y, Z"}]
        ```

        Otherwise, return a comprehensive list of questions (aim for 15-30 questions in round 1):
        ```json
        [
          {
            "id": "q1",
            "category": "data|ux|workflow|features|integration|security|technical|other",
            "question": "Your specific question?",
            "context": "Brief context about why this matters",
            "options": ["Option A", "Option B", "Option C", "Option D"]
          }
        ]
        ```
      PROMPT

      logger.detail("Interview prompt: #{prompt.length} chars (using #{@exploration_summary ? 'exploration' : 'static context'})")
      response = @claude.call(prompt)
      parse_questions(response)
    rescue StandardError => e
      logger.error("Failed to generate questions: #{e.message}")
      []
    end

    def parse_questions(response)
      # Extract JSON from response
      json_match = response.match(/```json\s*(.*?)\s*```/m)
      json_str = json_match ? json_match[1] : response

      JSON.parse(json_str.strip)
    rescue JSON::ParserError => e
      logger.warn("Failed to parse questions JSON: #{e.message}")
      []
    end

    def load_answers_from_file
      return unless File.exist?(@answers_file)

      data = JSON.parse(File.read(@answers_file))
      # Handle both formats: array of answers or { answers: [...] }
      answers_array = data.is_a?(Array) ? data : (data["answers"] || [])
      # Symbolize keys for each answer hash
      @answers = answers_array.map { |a| a.transform_keys(&:to_sym) }
    rescue JSON::ParserError
      @answers = []
    end

    def load_questions_history
      return unless File.exist?(@questions_history_file)

      data = JSON.parse(File.read(@questions_history_file))
      @all_questions_asked = data["questions"] || []
    rescue JSON::ParserError
      @all_questions_asked = []
    end

    def add_questions_to_history(questions, round)
      questions.each do |q|
        @all_questions_asked << {
          id: q["id"],
          question: q["question"],
          category: q["category"],
          round: round,
          asked_at: Time.now.iso8601
        }
      end
      save_questions_history
    end

    def save_questions_history
      data = {
        questions: @all_questions_asked,
        total_count: @all_questions_asked.count,
        rounds_completed: @all_questions_asked.map { |q| q[:round] || q["round"] }.uniq.max || 0,
        updated_at: Time.now.iso8601
      }
      File.write(@questions_history_file, JSON.pretty_generate(data))
    end

    def calculate_current_round
      # Round is based on how many question batches have been generated
      return 1 if @all_questions_asked.empty?

      # Each time we generate questions and get answers, that's a round
      # Look at unique rounds in history
      rounds_in_history = @all_questions_asked.map { |q| q[:round] || q["round"] }.compact.uniq
      last_round = rounds_in_history.max || 0

      # If we have unanswered questions from current round, stay on that round
      questions_from_last_round = @all_questions_asked.select { |q| (q[:round] || q["round"]) == last_round }
      answered_question_texts = @answers.map { |a| a[:question] }
      unanswered = questions_from_last_round.reject { |q| answered_question_texts.include?(q[:question] || q["question"]) }

      if unanswered.any?
        # Still have unanswered questions from last round
        last_round
      else
        # All questions answered, move to next round
        last_round + 1
      end
    end

    def deduplicate_questions(new_questions)
      return new_questions if @all_questions_asked.empty?

      # Build list of existing question texts (normalized)
      existing_texts = @all_questions_asked.map { |q| normalize_question(q[:question] || q["question"]) }

      # Also include answered questions
      answered_texts = @answers.map { |a| normalize_question(a[:question]) }
      all_existing = (existing_texts + answered_texts).compact.uniq

      # Filter out duplicates
      unique_questions = new_questions.reject do |q|
        next false if q["done"]  # Don't filter "done" markers

        normalized = normalize_question(q["question"])
        is_duplicate = all_existing.any? { |existing| questions_similar?(normalized, existing) }

        if is_duplicate
          logger.detail("  Filtered duplicate: #{q["question"][0, 50]}...")
        end

        is_duplicate
      end

      filtered_count = new_questions.count - unique_questions.count
      logger.info("Filtered #{filtered_count} duplicate questions") if filtered_count > 0

      unique_questions
    end

    def normalize_question(text)
      return "" unless text

      text.downcase
          .gsub(/[^\w\s]/, '')  # Remove punctuation
          .gsub(/\s+/, ' ')     # Normalize whitespace
          .strip
    end

    def questions_similar?(q1, q2)
      return false if q1.empty? || q2.empty?

      # Check for exact match
      return true if q1 == q2

      # Check for high word overlap (>70% of words match)
      words1 = q1.split.to_set
      words2 = q2.split.to_set

      return false if words1.empty? || words2.empty?

      intersection = words1 & words2
      union = words1 | words2

      similarity = intersection.size.to_f / union.size
      similarity > 0.7
    end

    def save_questions(questions, round)
      data = {
        round: round,
        questions: questions,
        generated_at: Time.now.iso8601
      }
      File.write(@questions_file, JSON.pretty_generate(data))
      logger.file("Saved questions to: #{@questions_file}")
    end

    def ask_questions_interactive(questions)
      questions.each do |q|
        next if q["done"]

        answer = ask_single_question(q)
        @answers << {
          question: q["question"],
          category: q["category"],
          answer: answer,
          context: q["context"]
        }
      end
    end

    def ask_single_question(q)
      puts ""
      puts Orchestrator.pastel.cyan("━" * 70)
      puts Orchestrator.pastel.yellow("[#{q["category"]&.upcase || "QUESTION"}]")
      puts Orchestrator.pastel.white.bold(q["question"])
      puts Orchestrator.pastel.dim(q["context"]) if q["context"]
      puts ""

      # Display options if available
      options = q["options"] || []
      if options.any?
        options.each_with_index do |opt, idx|
          puts "  #{idx + 1}. #{opt}"
        end
        puts "  #{options.length + 1}. Other (type your answer)"
        puts ""
      end

      print Orchestrator.pastel.green("Your answer: ")
      input = $stdin.gets&.chomp || ""

      # Handle option selection
      if options.any? && input.match?(/^\d+$/)
        idx = input.to_i - 1
        if idx >= 0 && idx < options.length
          return options[idx]
        elsif idx == options.length
          print Orchestrator.pastel.green("Please specify: ")
          return $stdin.gets&.chomp || ""
        end
      end

      input
    end

    def format_previous_qa
      parts = []

      # Section 1: Answered questions (settled decisions)
      if @answers.any?
        by_category = @answers.group_by { |qa| qa[:category] || "general" }

        parts << "SETTLED DECISIONS (#{@answers.count} answered):"

        by_category.each do |category, qas|
          parts << "\n[#{category.upcase}]"
          qas.each do |qa|
            parts << "  Q: #{qa[:question]}"
            parts << "  A: >>> #{qa[:answer]} <<<"
            parts << ""
          end
        end
      end

      # Section 2: Questions asked but not yet answered (pending)
      answered_texts = @answers.map { |a| a[:question] }
      pending = @all_questions_asked.reject { |q| answered_texts.include?(q[:question] || q["question"]) }

      if pending.any?
        parts << "\nQUESTIONS ALREADY ASKED (awaiting answers - #{pending.count} pending):"
        pending.each do |q|
          parts << "  - #{q[:question] || q["question"]}"
        end
      end

      return "None yet - this is the first round" if parts.empty?

      parts << "\n\nCRITICAL: DO NOT re-ask any of the questions above. They have either been answered or are already pending."
      parts.join("\n")
    end

    def format_models
      models = @full_context[:existing_models] || []
      return "No models found" if models.empty?

      models.map { |m| "- #{m[:name]} (#{m[:file]})" }.join("\n")
    end

    def format_graphql
      files = @full_context[:existing_graphql] || []
      return "No GraphQL found" if files.empty?

      # Group by type
      types = files.select { |f| f.include?("/types/") }
      mutations = files.select { |f| f.include?("/mutations/") }
      queries = files.select { |f| f.include?("/queries/") }

      parts = []
      parts << "Types (#{types.count}): #{types.first(5).join(", ")}#{types.count > 5 ? "..." : ""}" if types.any?
      parts << "Mutations (#{mutations.count}): #{mutations.first(5).join(", ")}#{mutations.count > 5 ? "..." : ""}" if mutations.any?
      parts << "Queries (#{queries.count}): #{queries.first(5).join(", ")}#{queries.count > 5 ? "..." : ""}" if queries.any?

      parts.join("\n")
    end

    def format_components
      components = @full_context[:existing_components] || []
      return "No React components found" if components.empty?

      "#{components.count} components: #{components.first(10).join(", ")}#{components.count > 10 ? "..." : ""}"
    end

    def format_structure
      structure = @full_context[:workspace_structure] || {}
      return "Empty workspace" if structure.empty?

      structure.map { |dir, count| "#{dir}: #{count} items" }.join("\n")
    end

    def generate_spec
      logger.info("Generating enhanced specification in parallel...")

      # Load context files content
      context_content = load_context_files

      # Build shared context for all sections
      shared_context = <<~CONTEXT
        ===== ORIGINAL PLAN/GOAL =====
        #{@plan}

        ===== EXISTING DATABASE SCHEMA =====
        #{@full_context[:schema] || "No schema yet"}

        ===== PROJECT CONTEXT DOCUMENTS =====
        #{context_content}

        ===== INTERVIEW Q&A (User's Requirements) =====
        #{format_previous_qa}

        ===== EXISTING CODEBASE =====
        Models: #{format_models}
        GraphQL: #{format_graphql}
        Components: #{format_components}
      CONTEXT

      # Define sections to generate in parallel
      sections = [
        { name: "Project Overview", instruction: "Write a clear description of what we're building. Include the problem being solved and the target users." },
        { name: "Core Features", instruction: "List all features with detailed requirements. Be specific about what each feature does." },
        { name: "Technical Architecture", instruction: "Describe the stack, patterns, and key technical decisions based on existing code." },
        { name: "Data Model", instruction: "Define entities, relationships, and key fields. Reference the existing schema." },
        { name: "UI/UX Requirements", instruction: "Describe screens, flows, and user interactions." },
        { name: "API/Integration Points", instruction: "Detail how to integrate with the Pylon API based on the docs. Reference specific endpoints." },
        { name: "Security & Authorization", instruction: "Define the auth model based on interview answers." },
        { name: "Edge Cases & Error Handling", instruction: "Cover sync failures, conflicts, and error scenarios per interview." },
        { name: "Out of Scope", instruction: "List what we're NOT building for MVP." },
        { name: "Implementation Notes", instruction: "Provide specific guidance for building each feature." }
      ]

      logger.info("Generating #{sections.length} sections in parallel...")

      # Generate all sections in parallel using threads
      results = {}
      threads = sections.map do |section|
        Thread.new do
          prompt = <<~PROMPT
            Based on the project context below, write the "#{section[:name]}" section of a project specification.

            #{section[:instruction]}

            #{shared_context}

            Write ONLY the "#{section[:name]}" section. Format as clean markdown with a ## heading.
            Be specific and actionable. Reference actual API endpoints and data structures from the context.
          PROMPT

          begin
            result = @claude.call(prompt, timeout: 180)
            results[section[:name]] = result
            logger.detail("Completed section: #{section[:name]}")
          rescue StandardError => e
            logger.error("Failed to generate section #{section[:name]}: #{e.message}")
            results[section[:name]] = "## #{section[:name]}\n\n*Failed to generate: #{e.message}*"
          end
        end
      end

      # Wait for all threads to complete
      threads.each(&:join)

      # Combine sections in order
      spec = "# Project Specification\n\n"
      sections.each do |section|
        spec += results[section[:name]] || "## #{section[:name]}\n\n*Not generated*"
        spec += "\n\n"
      end

      spec
    end

    def load_context_files
      # Use the ContextLoader to load all context - no truncation
      @context_loader.load_raw_context
    rescue StandardError => e
      logger.warn("Failed to load context files: #{e.message}")
      "Failed to load context files"
    end

    def save_spec(spec)
      spec_file = File.join(@config.memory_dir, "spec.md")
      File.write(spec_file, spec)
      logger.file("Saved spec to: #{spec_file}")

      # Also save interview data as JSON
      interview_file = File.join(@config.logs_dir, "interview.json")
      File.write(interview_file, JSON.pretty_generate({
        plan: @plan,
        answers: @answers,
        spec: spec,
        timestamp: Time.now.iso8601
      }))
      logger.file("Saved interview data to: #{interview_file}")
    end
  end
end

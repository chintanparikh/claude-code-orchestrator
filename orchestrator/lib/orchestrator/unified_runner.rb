# frozen_string_literal: true

module Orchestrator
  # Single unified runner for all orchestration
  # Automatically handles both new and existing codebases
  class UnifiedRunner
    attr_reader :config, :state, :logger, :workspace

    def initialize(options = {})
      @config = options[:config] || Orchestrator.config
      @workspace = options[:workspace] || @config.workspace
      @state = State.new(config: @config)
      @logger = Orchestrator.logger
      @options = options
      @features = []
      @changesets = []
      @codebase_analysis = nil

      # Debug: log key options
      if @config.verbose
        @logger.detail("Options: skip_interview=#{options[:skip_interview].inspect}, skip_specs=#{options[:skip_specs].inspect}")
      end
    end

    # Main entry point
    def run
      logger.banner("ORCHESTRATOR")
      logger.info("Workspace: #{@workspace}")
      logger.info("")

      start_time = Time.now

      begin
        # Phase 1: Analyze codebase (always - gives context even if empty)
        analyze_codebase

        # Phase 2: Interview (unless skipped)
        if @options[:skip_interview]
          logger.info("Skipping interview phase (--skip_interview)")
        else
          run_interview_phase
        end

        # Phase 3: Feature Decomposition (uses codebase analysis for context)
        features_data = decompose_features

        # Phase 3.5: Feature Validation (user review before continuing)
        if @config.enable_feature_validation
          features_data = validate_features_with_user(features_data)
        end

        # Phase 4: Extract patterns (task-scoped, based on layer types in features)
        extract_patterns(features_data)

        # Phase 5: Convert to feature objects and generate specs
        @features = convert_features(features_data)
        generate_feature_specs(features_data) unless @options[:skip_specs]

        unless @features.any?
          logger.error("No features to implement")
          return false
        end

        log_features_summary

        # Phase 5: Build all layers via DAG execution
        success = execute_dag

        unless success
          logger.error("Build phase failed")
          return false
        end

        # Phase 6: Debug Phase (if enabled)
        if @config.enable_debug_phase
          debug_result = run_debug_phase
          unless debug_result == :complete || debug_result == :skipped
            logger.info("Debug phase in progress - re-run after debugging")
            return false
          end
        end

        # Phase 7: Run QA (regression-aware - handles both new and existing)
        qa_success = run_qa

        # Summary
        log_summary(start_time, qa_success)

        qa_success
      rescue StandardError => e
        logger.error("Orchestration failed: #{e.message}")
        logger.error(e.backtrace.first(5).join("\n"))
        false
      end
    end

    # Setup only - run all prep phases but don't execute
    # Returns true and outputs ready layers for parallel execution
    def setup_only
      logger.banner("ORCHESTRATOR SETUP")
      logger.info("Workspace: #{@workspace}")
      logger.info("")
      setup_start = Time.now

      begin
        # Phase 1: Analyze codebase
        phase_start = Time.now
        logger.info("━" * 50)
        logger.info("PHASE 1/5: Analyzing codebase...")
        analyze_codebase
        logger.ok("Codebase analysis complete (#{elapsed_time(phase_start)})")
        logger.info("")

        # Phase 2: Interview
        if @options[:skip_interview]
          logger.info("PHASE 2/5: Skipping interview (--skip_interview)")
        else
          phase_start = Time.now
          logger.info("━" * 50)
          logger.info("PHASE 2/5: Running interview...")
          run_interview_phase
          logger.ok("Interview phase complete (#{elapsed_time(phase_start)})")
        end
        logger.info("")

        # Phase 3: Feature Decomposition
        phase_start = Time.now
        logger.info("━" * 50)
        logger.info("PHASE 3/5: Decomposing features...")
        features_data = decompose_features
        logger.ok("Feature decomposition complete (#{elapsed_time(phase_start)})")
        logger.info("")

        # Phase 3.5: Feature Validation (user review before continuing)
        if @config.enable_feature_validation
          features_data = validate_features_with_user(features_data)
        end

        # Phase 4: Extract patterns (task-scoped)
        phase_start = Time.now
        logger.info("━" * 50)
        logger.info("PHASE 4/5: Extracting patterns...")
        extract_patterns(features_data)
        logger.ok("Pattern extraction complete (#{elapsed_time(phase_start)})")
        logger.info("")

        # Phase 5: Convert to feature objects and generate specs
        phase_start = Time.now
        logger.info("━" * 50)
        logger.info("PHASE 5/5: Generating feature specs...")
        @features = convert_features(features_data)
        generate_feature_specs(features_data) unless @options[:skip_specs]
        logger.ok("Feature specs complete (#{elapsed_time(phase_start)})")
        logger.info("")

        logger.ok("Total setup time: #{elapsed_time(setup_start)}")

        unless @features.any?
          logger.error("No features to implement")
          return false
        end

        log_features_summary

        # Phase 6: Validate DAG and output ready layers
        output_ready_layers

        true
      rescue StandardError => e
        logger.error("Setup failed: #{e.message}")
        logger.error(e.backtrace.first(5).join("\n"))
        false
      end
    end

    # Resume from saved state
    def resume
      logger.banner("RESUMING ORCHESTRATION")

      unless @state.in_progress?
        logger.error("No orchestration in progress to resume")
        return false
      end

      # Reload features
      decomposer = FeatureDecomposer.new(config: @config)
      features_data = decomposer.load_features

      unless features_data
        logger.error("Could not load features data")
        return false
      end

      @features = decomposer.to_incremental_features(features_data)
      logger.info("Resuming with #{@features.count} features")

      # Continue DAG execution
      success = execute_dag
      return false unless success

      run_qa
    end

    # Run only QA
    def qa_only
      logger.banner("QA ONLY")

      qa = RegressionQA.new(
        workspace: @workspace,
        changesets: @changesets
      )
      qa.run(mode: :targeted, features: @features)
    end

    # Run only validation
    def validate_only
      logger.banner("VALIDATION ONLY")

      validator = Validator.new
      validator.run_all
    end

    # Analyze codebase only (for inspection)
    def analyze_only
      logger.banner("CODEBASE ANALYSIS")

      analyze_codebase
      output_analysis
      @codebase_analysis
    end

    # Clean state
    def clean
      logger.banner("CLEANING STATE")

      @state.reset!

      features_file = @config.features_file
      if File.exist?(features_file)
        File.delete(features_file)
        logger.info("Removed: #{features_file}")
      end

      logs_dir = @config.logs_dir
      if File.directory?(logs_dir)
        FileUtils.rm_rf(logs_dir)
        FileUtils.mkdir_p(logs_dir)
        logger.info("Cleaned: #{logs_dir}")
      end

      logger.ok("State cleaned")
      true
    end

    private

    # Extract implementation patterns from codebase, scoped to what's needed for features
    def extract_patterns(features_data)
      logger.info("Extracting patterns for feature layer types...")

      extractor = PatternExtractor.new(config: @config)

      # Check if patterns already extracted
      existing = extractor.load_patterns
      if existing && existing['patterns']&.any?
        logger.ok("Using existing patterns (#{existing['patterns'].keys.length} pattern types)")

        # Still check for unresolved ambiguities
        if existing['ambiguities']&.any? && !ambiguities_resolved?(existing['ambiguities'])
          handle_pattern_ambiguities(existing['ambiguities'])
        end

        return existing
      end

      result = extractor.extract_for_features(features_data)

      if result[:patterns].any?
        logger.ok("Extracted #{result[:patterns].keys.length} pattern types from codebase")

        # Handle ambiguities by asking user
        if result[:ambiguities]&.any?
          handle_pattern_ambiguities(result[:ambiguities])
        end
      else
        logger.info("No existing patterns found - this appears to be a new codebase")
      end

      result
    end

    # Check if ambiguities have been resolved (answers exist)
    def ambiguities_resolved?(ambiguities)
      resolutions_file = File.join(@config.memory_dir, 'pattern_resolutions.json')
      return false unless File.exist?(resolutions_file)

      resolutions = JSON.parse(File.read(resolutions_file))
      ambiguities.all? { |amb| resolutions.key?(amb[:pattern]&.to_s || amb['pattern']&.to_s) }
    rescue StandardError
      false
    end

    # Handle pattern ambiguities by asking user to clarify
    def handle_pattern_ambiguities(ambiguities)
      resolutions_file = File.join(@config.memory_dir, 'pattern_resolutions.json')
      questions_file = File.join(@config.memory_dir, 'pattern_questions.json')

      # Check if already resolved
      if File.exist?(resolutions_file)
        resolutions = JSON.parse(File.read(resolutions_file))
        unresolved = ambiguities.reject { |amb| resolutions.key?(amb[:pattern]&.to_s || amb['pattern']&.to_s) }
        return if unresolved.empty?

        ambiguities = unresolved
      end

      logger.warn("Found #{ambiguities.length} ambiguous patterns that need clarification")

      # Build questions for Claude to ask
      questions = ambiguities.map.with_index do |amb, idx|
        pattern = amb[:pattern] || amb['pattern']
        {
          id: "pattern_#{idx}",
          pattern: pattern,
          question: amb[:question] || amb['question'] || "How should #{pattern} be implemented?",
          context: amb[:message] || amb['message'],
          approaches: amb[:approaches] || amb['approaches'] || []
        }
      end

      # Save questions for Claude to present
      File.write(questions_file, JSON.pretty_generate(questions))

      logger.info("")
      logger.info("=" * 60)
      logger.info("PATTERN CLARIFICATION NEEDED")
      logger.info("=" * 60)
      logger.info("")
      logger.info("Questions saved to: #{questions_file}")
      logger.info("")

      # Output instruction for Claude Code to act on
      puts ""
      puts "CLAUDE_ACTION_REQUIRED:"
      if @config.instance_id
        puts "Instance: #{@config.instance_id}"
      end
      puts "Multiple implementation patterns detected in the codebase that need clarification."
      puts ""
      puts "Please ask the user about each pattern using the AskUserQuestion tool:"
      questions.each do |q|
        puts ""
        puts "  Pattern: #{q[:pattern]}"
        puts "  Context: #{q[:context]}"
        puts "  Question: #{q[:question]}"
        if q[:approaches]&.any?
          puts "  Options found: #{q[:approaches].join(', ')}"
        end
      end
      puts ""
      puts "Save the user's answers as JSON to: #{resolutions_file}"
      puts "Format: {\"pattern_name\": \"chosen_approach\", ...}"
      if @config.instance_id
        puts "To resume after saving answers: bundle exec orchestrator run --instance #{@config.instance_id}"
      else
        puts "After saving answers, run the orchestrator again to continue."
      end
      puts ""

      exit(3) # Exit code 3 for pattern clarification needed
    end

    # Always analyze the codebase - even empty projects benefit from structure detection
    def analyze_codebase
      logger.info("Analyzing codebase...")

      analyzer = CodebaseAnalyzer.new(workspace: @workspace)
      @codebase_analysis = analyzer.analyze

      # Log what we found
      file_count = @codebase_analysis.structure[:file_counts]&.values&.sum || 0
      if file_count > 0
        logger.ok("Found existing codebase: #{file_count} files")
        logger.detail("  Framework: #{@codebase_analysis.patterns[:backend]&.keys&.first || "unknown"}")
        logger.detail("  Tests: #{@codebase_analysis.test_coverage[:file_count] || 0} test files")
      else
        logger.ok("Empty/new project detected")
      end
    end

    # Run interview phase
    def run_interview_phase
      interviewer = Interviewer.new(config: @config)

      if interviewer.has_answers?
        logger.info("Interview already completed, proceeding...")
        return
      end

      result = interviewer.run

      if result[:status] == "questions"
        questions_file = File.join(@config.memory_dir, "interview_questions.json")
        answers_file = File.join(@config.memory_dir, "interview_answers.json")

        logger.info("")
        logger.info("=" * 60)
        logger.info("INTERVIEW QUESTIONS GENERATED")
        logger.info("=" * 60)
        logger.info("")
        logger.info("Questions saved to: #{questions_file}")
        logger.info("")

        # Output instruction for Claude Code to act on
        puts ""
        puts "CLAUDE_ACTION_REQUIRED:"
        if @config.instance_id
          puts "Instance: #{@config.instance_id}"
        end
        puts "Please present the interview questions to the user interactively."
        puts "Read the questions from: #{questions_file}"
        puts "Use the AskUserQuestion tool to ask each question (or group related questions)."
        puts "Save the user's answers as a JSON array to: #{answers_file}"
        puts "Format: [{\"id\": \"q1\", \"answer\": \"user's answer\"}, ...]"
        if @config.instance_id
          puts "To resume after saving answers: bundle exec orchestrator run --instance #{@config.instance_id}"
        else
          puts "After saving answers, run the orchestrator again to continue."
        end
        puts ""

        exit(2)
      end
    end

    # Validate features with user before continuing
    def validate_features_with_user(features_data)
      validator = FeatureValidator.new(config: @config)

      result = validator.request_validation(features_data)

      case result
      when :continue
        # User approved or modifications applied, continue
        # Reload features in case they were modified
        if File.exist?(@config.features_file)
          features_data = JSON.parse(File.read(@config.features_file))
        end
        features_data
      when :regenerate
        # User wants to regenerate features
        logger.info("Regenerating features based on user feedback...")
        decompose_features
      when :exit
        # Waiting for user response
        exit(4)
      end
    end

    # Decompose features - decomposer uses codebase analysis to understand context
    def decompose_features
      decomposer = FeatureDecomposer.new(codebase_analysis: @codebase_analysis, config: @config)

      if decomposer.features_exist?
        logger.info("Using existing features decomposition")
        features_data = decomposer.load_features

        unless features_data
          logger.warn("Could not load existing features, re-decomposing...")
          features_data = decomposer.decompose
        end
      else
        features_data = decomposer.decompose
      end

      # Run Architecture Skeptic if enabled (skip if already reviewed)
      if @config.enable_architecture_skeptic && !architecture_already_reviewed?
        features_data = run_architecture_review(features_data, decomposer)
      elsif architecture_already_reviewed?
        logger.info("Skipping architecture review (already completed)")
      end

      # Update state
      @state.features = features_data["features"].map { |f| f["id"] }
      @state.save!

      features_data
    end

    # Run architecture review with potential iterations
    def run_architecture_review(features_data, decomposer)
      goal = @config.load_goal
      skeptic = ArchitectureSkeptic.new
      iteration = 0
      max_iterations = @config.architecture_skeptic_max_iterations

      loop do
        iteration += 1
        logger.info("Architecture review iteration #{iteration}/#{max_iterations}")

        result = skeptic.review(
          goal: goal,
          features_data: features_data,
          codebase_analysis: @codebase_analysis
        )

        # Store review result
        @state["architecture_review"] = {
          verdict: result.verdict.to_s,
          confidence: result.confidence,
          concerns_count: result.concerns.count,
          missing_features_count: result.missing_features.count,
          recommendation: result.recommendation.to_s,
          iteration: iteration
        }
        @state.save!

        # If approved or max iterations reached, continue
        if result.approved?
          logger.ok("Architecture approved after #{iteration} iteration(s)")
          break
        end

        if iteration >= max_iterations
          logger.warn("Max architecture review iterations reached")
          if result.rejected?
            logger.error("Architecture was REJECTED but proceeding (max iterations)")
          end
          break
        end

        # Apply revisions and re-decompose if needed
        if result.needs_revision? || result.rejected?
          logger.info("Applying architecture revisions...")

          # If there are missing features or dependency changes, re-decompose
          if result.missing_features.any? || result.revised_dependencies.any?
            revised_data = skeptic.apply_revisions(features_data, result)

            # Save revised features
            File.write(@config.features_file, JSON.pretty_generate(revised_data))

            # For significant changes, ask decomposer to fill in missing features
            if result.missing_features.any?
              logger.info("Re-decomposing to fill in #{result.missing_features.count} missing features...")
              features_data = decomposer.decompose  # Re-run decomposition
            else
              features_data = revised_data
            end
          else
            # Only minor concerns - log and continue
            logger.warn("Architecture has concerns but no structural changes needed")
            break
          end
        end
      end

      features_data
    end

    # Convert to feature objects
    def convert_features(features_data)
      decomposer = FeatureDecomposer.new(config: @config)
      decomposer.to_incremental_features(features_data)
    end

    # Generate detailed specs
    def generate_feature_specs(features_data)
      specs_dir = File.join(@config.memory_dir, "feature_specs")
      feature_ids = features_data["features"].map { |f| f["id"] }
      generator = FeatureSpecGenerator.new(config: @config)

      if File.directory?(specs_dir) && Dir.glob(File.join(specs_dir, "*.md")).any?
        logger.info("Validating existing feature specs...")
        validation = generator.validate_specs(specs_dir, feature_ids)

        if validation[:valid]
          logger.ok("All existing feature specs are valid")

          # Still run spec critic on existing specs if enabled
          if @config.enable_spec_critic
            run_spec_critic_on_all(features_data, specs_dir)
          end
          return
        end

        to_regenerate = validation[:missing] + validation[:invalid]
        logger.warn("Found #{to_regenerate.count} specs to regenerate")

        validation[:invalid].each do |fid|
          spec_file = File.join(specs_dir, "#{fid}.md")
          File.delete(spec_file) if File.exist?(spec_file)
        end
      end

      # Use parallel output mode if requested
      parallel_output = @options[:parallel_specs] == true
      result = generator.generate_all(features_data, parallel_output: parallel_output)

      # If parallel output mode, exit to let Claude spawn Task agents
      if result[:status] == :parallel_output
        logger.info("Spec generation prompts output for parallel execution.")
        logger.info("Claude Code should spawn Task agents to generate specs.")
        exit(5)  # Exit code 5 for parallel spec generation needed
      end

      unless result[:success]
        logger.error("Feature spec generation failed!")
        raise BuildError, "Failed to generate feature specs: #{result[:failed_features].join(", ")}"
      end

      logger.ok("All #{result[:generated]} feature specs generated")

      # Run spec critic if enabled
      if @config.enable_spec_critic
        run_spec_critic_on_all(features_data, specs_dir)
      end
    end

    # Run spec critic on all feature specs
    def run_spec_critic_on_all(features_data, specs_dir)
      logger.info("Running spec critic on feature specs...")

      critic = FeatureSpecCritic.new
      features = features_data["features"]
      issues_found = 0
      specs_improved = 0

      features.each do |feature|
        spec_file = File.join(specs_dir, "#{feature["id"]}.md")
        next unless File.exist?(spec_file)

        spec_content = File.read(spec_file)
        result = critic.critique(feature_data: feature, spec_content: spec_content)

        # Store result in state
        @state["spec_critic_results"] ||= {}
        @state["spec_critic_results"][feature["id"]] = {
          verdict: result.verdict.to_s,
          confidence: result.confidence,
          issues_count: result.issues.count,
          blockers_count: result.blockers.count,
          recommendation: result.recommendation.to_s
        }

        if result.rejected?
          logger.error("Spec for #{feature["name"]} was REJECTED by critic")
          issues_found += result.issues.count

          # If auto-improve is enabled and spec was rejected, log feedback
          # In a more advanced version, we could regenerate the spec
          if @config.spec_critic_auto_improve
            feedback = critic.generate_regeneration_feedback(result)
            logger.detail("Regeneration feedback saved for #{feature["name"]}")

            # Save feedback for potential manual or automated regeneration
            feedback_file = File.join(specs_dir, "#{feature["id"]}_critic_feedback.md")
            File.write(feedback_file, feedback)
          end

        elsif result.needs_improvement?
          logger.warn("Spec for #{feature["name"]} needs improvement")
          issues_found += result.issues.count

          # Apply improvements if auto-improve is enabled
          if @config.spec_critic_auto_improve && (result.improvements.any? || result.missing_sections.any?)
            improved_spec = critic.apply_improvements(spec_content, result)
            File.write(spec_file, improved_spec)
            specs_improved += 1
            logger.detail("Auto-improved spec for #{feature["name"]}")
          end
        end
      end

      @state.save!

      if issues_found > 0
        logger.warn("Spec critic found #{issues_found} total issues across specs")
        logger.info("#{specs_improved} specs were auto-improved") if specs_improved > 0
      else
        logger.ok("All specs passed critic review")
      end
    end

    def log_features_summary
      logger.info("")
      logger.info("Features to implement: #{@features.count}")

      @features.each do |f|
        creates = f.layers.layers.count(&:create?)
        edits = f.layers.layers.count(&:edit?)
        ops = []
        ops << "#{creates} create" if creates > 0
        ops << "#{edits} edit" if edits > 0
        logger.detail("  - #{f.name} (#{ops.join(", ")})")
      end
    end

    # Execute the feature DAG
    def execute_dag
      logger.info("")
      logger.info("Executing feature DAG...")

      guidelines = load_guidelines

      executor = DagExecutor.new(
        features: @features,
        workspace: @workspace
      )

      dag_viz = executor.to_visualization_format
      logger.detail("DAG: #{dag_viz[:nodes].count} nodes, #{dag_viz[:edges].count} edges")

      success = executor.execute(guidelines: guidelines)

      # Collect changesets
      @features.each do |f|
        @changesets.concat(f.changesets)
      end

      if @changesets.any?
        creates = @changesets.count(&:create?)
        edits = @changesets.count(&:edit?)
        logger.info("Changesets: #{creates} creates, #{edits} edits")
      end

      # Run code review if enabled
      run_code_reviews if @config.respond_to?(:enable_code_review) && @config.enable_code_review

      success
    end

    def run_code_reviews
      @features.each do |feature|
        next if feature.changesets.empty?

        logger.info("Running code review for: #{feature.name}")
        reviewer = CodeReviewer.new(feature: feature.to_h.transform_keys(&:to_s))
        reviewer.review
      end
    end

    # Run debug phase - starts server, opens browser, iterates until working
    def run_debug_phase
      logger.info("")
      logger.info("Running Debug Phase...")

      debug_runner = DebugRunner.new(config: @config, workspace: @workspace)
      debug_runner.run
    end

    # Run QA - always regression-aware (just finds no affected tests for new projects)
    def run_qa
      logger.info("")
      logger.info("Running QA...")

      qa = RegressionQA.new(
        workspace: @workspace,
        changesets: @changesets
      )

      qa.run(mode: :targeted, features: @features)
    end

    def load_guidelines
      guidelines_file = @options[:guidelines] || File.join(@config.context_dir, "GUIDELINES.md")
      return nil unless File.exist?(guidelines_file)

      File.read(guidelines_file)
    end

    # Check if architecture review has already been completed
    def architecture_already_reviewed?
      review = @state["architecture_review"]
      return false unless review

      # Check if the review resulted in approval or was already processed
      verdict = review["verdict"] || review[:verdict]
      verdict == "approved" || verdict == "approved_with_concerns"
    end

    def elapsed_time(start_time)
      seconds = Time.now - start_time
      if seconds < 60
        "#{seconds.round(1)}s"
      else
        minutes = (seconds / 60).floor
        secs = (seconds % 60).round
        "#{minutes}m #{secs}s"
      end
    end

    def output_analysis
      return unless @codebase_analysis

      logger.info("")
      logger.info("=== Codebase Analysis ===")

      if @codebase_analysis.structure[:file_counts]&.any?
        logger.info("")
        logger.info("Files by type:")
        @codebase_analysis.structure[:file_counts].each do |ext, count|
          logger.detail("  .#{ext}: #{count}")
        end
      end

      if @codebase_analysis.patterns[:backend]&.any?
        logger.info("")
        logger.info("Backend patterns:")
        @codebase_analysis.patterns[:backend].each do |k, v|
          logger.detail("  #{k}: #{v}")
        end
      end

      if @codebase_analysis.test_coverage[:file_count]&.positive?
        logger.info("")
        logger.info("Test coverage:")
        logger.detail("  Framework: #{@codebase_analysis.test_coverage[:framework]}")
        logger.detail("  Test files: #{@codebase_analysis.test_coverage[:file_count]}")
      end
    end

    def log_summary(start_time, success)
      duration = Time.now - start_time
      minutes = (duration / 60).floor
      seconds = (duration % 60).round

      logger.info("")
      logger.banner("ORCHESTRATION COMPLETE")
      logger.info("Duration: #{minutes}m #{seconds}s")
      logger.info("Features: #{@features.count}")

      if @changesets.any?
        logger.info("Changes: #{@changesets.count(&:create?)} created, #{@changesets.count(&:edit?)} edited")
      end

      # Report on low confidence layers
      low_confidence = @state.low_confidence_layers
      if low_confidence.any?
        logger.warn("")
        logger.warn("Low Confidence Layers (may need review):")
        low_confidence.each do |entry|
          feature_id = entry["feature_id"] || entry[:feature_id]
          layer_idx = entry["layer_index"] || entry[:layer_index]
          confidence = entry["confidence"] || entry[:confidence]
          logger.warn("  - #{feature_id}:#{layer_idx} (#{(confidence * 100).round}% confidence)")
        end
      end

      if success
        logger.ok("All validations and tests passed!")
      else
        logger.error("Some validations or tests failed")
      end
    end

    # Validate DAG and output ready layers for parallel execution
    def output_ready_layers
      logger.info("")
      logger.banner("PARALLEL BUILD READY")

      # Validate DAG
      executor = DagExecutor.new(
        features: @features,
        workspace: @workspace
      )

      dag = executor.build_dag
      existing_nodes = dag[:nodes].select { |n| n[:type] == :existing }

      # Build a set of all files that will be created by features in the DAG
      # These should not be validated as pre-existing - they will be created during the build
      files_created_by_features = Set.new
      @features.each do |feature|
        feature.layers.layers.each do |layer|
          layer.files.each do |file|
            # Normalize the file path (remove TIMESTAMP placeholder)
            normalized = file.gsub(/TIMESTAMP/, '')
            files_created_by_features.add(file)
            files_created_by_features.add(normalized)
          end
        end
      end

      # Filter out missing dependencies that will be created by earlier features
      missing = existing_nodes.select do |n|
        next false unless n[:status] == :missing
        # If this file will be created by a feature, it's not truly missing
        !files_created_by_features.include?(n[:file_path])
      end

      if missing.any?
        logger.warn("Missing existing dependencies (will be created during build):")
        missing.each { |n| logger.warn("  - #{n[:file_path]}") }
        logger.info("Claude Code will create these files as reference patterns during the build.")
      else
        logger.ok("All existing dependencies validated")
      end

      # Count totals
      total_layers = dag[:nodes].count { |n| n[:type] == :layer }
      completed = @state.completed_layers.values.flatten.uniq.count

      logger.info("")
      logger.info("Total layers: #{total_layers}")
      logger.info("Completed: #{completed}")
      logger.info("Remaining: #{total_layers - completed}")
      logger.info("")
      logger.info("Run 'bundle exec bin/orchestrate parallel' to get ready layers for Task agents")
      logger.info("Or run 'bundle exec bin/orchestrate coordinator' to generate a coordinator prompt")
    end
  end
end

# frozen_string_literal: true

require "digest"

module Orchestrator
  class FeatureDecomposer
    attr_reader :claude, :context_loader, :logger, :config, :tech_stack_detector, :guidelines_loader, :codebase_explorer

    # Layer type mapping for conversion from legacy format (kept for backwards compatibility)
    LAYER_TYPE_MAP = {
      "0" => :database,
      "1" => :graphql_type,
      "2" => :graphql_mutation,
      "3" => :component,
      "4" => :integration,
      "5" => :test
    }.freeze

    def initialize(codebase_analysis: nil, config: nil)
      @claude = Claude.new(timeout: 300)
      @context_loader = ContextLoader.new
      @codebase_explorer = CodebaseExplorer.new(config: @config)
      @logger = Orchestrator.logger
      @config = config || Orchestrator.config
      @codebase_analysis = codebase_analysis
      @tech_stack_detector = TechStackDetector.new(@config.workspace)
      @guidelines_loader = GuidelinesLoader.new
      @exploration_summary = nil
    end

    def decompose
      logger.banner("PHASE 1: FEATURE DECOMPOSITION")

      logger.detail("  → Loading goal file...")
      goal = load_goal
      logger.detail("    Goal: #{goal.length} chars")

      # Try to use cached exploration from interview phase, or run our own
      logger.detail("  → Loading exploration context...")
      ensure_exploration_complete(goal)

      # Load reference images (mocks, screenshots, etc.)
      logger.detail("  → Loading reference images...")
      images = @context_loader.load_images
      if images.any?
        logger.info("Found #{images.count} reference images:")
        images.each { |img| logger.detail("  - #{img[:name]}") }
      else
        logger.detail("    No images found")
      end

      logger.info("Goal: #{goal.lines.first&.strip&.slice(0, 80)}...")
      logger.info("Context ready: #{@exploration_summary&.length || 0} chars (exploration-based)")

      logger.detail("  → Building decomposition prompt...")
      prompt = build_decomposition_prompt(goal, @exploration_summary || "", images: images)
      logger.detail("    Prompt: #{prompt.length} chars")

      logger.info("Calling Claude to decompose goal into features...")
      start_time = Time.now

      # Pass images to Claude for visual reference
      response = @claude.call(prompt, output_file: decomposition_log_file, images: images)
      features_data = @claude.extract_json(response)

      duration = Time.now - start_time
      logger.ok("Features extracted (#{duration.round(1)}s)")

      validate_features(features_data)
      save_features(features_data)

      log_features_summary(features_data)

      features_data
    end

    # Load cached exploration or run new exploration
    def ensure_exploration_complete(goal)
      exploration_cache_file = File.join(@config.memory_dir, "exploration_cache.json")
      goal_hash = Digest::MD5.hexdigest(goal.to_s)[0..8]

      # Check for cached exploration from interview phase
      if File.exist?(exploration_cache_file)
        cache = JSON.parse(File.read(exploration_cache_file))
        if cache["workspace"] == @config.workspace && cache["goal_hash"] == goal_hash
          logger.info("Using cached exploration from interview phase")
          @exploration_summary = cache["summary"]
          return
        end
      end

      # Run our own exploration
      logger.info("Running codebase exploration (Sonnet with Glob/Grep/Read)...")
      result = @codebase_explorer.explore_for_goal(goal)
      @exploration_summary = result[:summary]

      # Cache for later phases
      cache_data = {
        workspace: @config.workspace,
        goal_hash: goal_hash,
        summary: @exploration_summary,
        duration: result[:duration],
        cached_at: Time.now.iso8601
      }
      File.write(exploration_cache_file, JSON.pretty_generate(cache_data))
      logger.ok("Exploration complete and cached")
    end

    # Convert decomposition output to IncrementalFeature objects
    def to_incremental_features(features_data = nil)
      features_data ||= load_features
      return [] unless features_data

      features_data["features"].map do |f|
        convert_to_incremental_feature(f)
      end
    end

    def load_features
      return nil unless File.exist?(@config.features_file)

      JSON.parse(File.read(@config.features_file))
    rescue JSON::ParserError
      nil
    end

    def features_exist?
      File.exist?(@config.features_file) && File.size(@config.features_file).positive?
    end

    private

    def load_goal
      goal = @config.load_goal
      raise Error, "No goal file found at #{@config.goal_file}" unless goal

      goal
    end

    def decomposition_log_file
      File.join(@config.logs_dir, "features_decomposition.json")
    end

    def build_incremental_context(base_context)
      parts = [base_context]

      if @codebase_analysis
        parts << "\n\n## EXISTING CODEBASE ANALYSIS\n"
        parts << "This is an INCREMENTAL feature - you're adding to an existing codebase.\n\n"

        # Structure
        if @codebase_analysis.structure
          parts << "### Structure\n"
          parts << "- Key files: #{@codebase_analysis.structure[:key_files]&.take(10)&.join(", ")}\n"
          parts << "- File types: #{@codebase_analysis.structure[:file_counts]&.map { |k, v| "#{k}(#{v})" }&.join(", ")}\n"
        end

        # Patterns
        if @codebase_analysis.patterns
          parts << "\n### Detected Patterns\n"
          parts << "- Backend: #{@codebase_analysis.patterns[:backend]&.keys&.join(", ")}\n"
          parts << "- Frontend: #{@codebase_analysis.patterns[:frontend]&.keys&.join(", ")}\n"
        end

        # Entry points
        if @codebase_analysis.entry_points
          parts << "\n### Entry Points to Integrate With\n"
          @codebase_analysis.entry_points[:routes]&.take(10)&.each do |r|
            parts << "- Route: #{r[:name] || r[:path]}\n"
          end
          @codebase_analysis.entry_points[:services]&.take(10)&.each do |s|
            parts << "- Service: #{s}\n"
          end
        end

        # Conventions
        if @codebase_analysis.conventions
          parts << "\n### Conventions to Follow\n"
          @codebase_analysis.conventions.each do |category, conventions|
            conventions.each do |k, v|
              parts << "- #{category}/#{k}: #{v}\n"
            end
          end
        end
      end

      parts.join
    end

    def build_decomposition_prompt(goal, context, images: [])
      has_existing_code = @codebase_analysis &&
                          @codebase_analysis.structure[:file_counts]&.values&.sum.to_i > 0
      has_images = images.any?

      # Detect tech stack dynamically
      detected_stack = @tech_stack_detector.detect
      stack_description = @tech_stack_detector.format_for_prompt(detected_stack)

      # Load guidelines
      guidelines = @guidelines_loader.load_all
      guidelines_section = if guidelines.empty?
                             "No guidelines provided. Use best practices for the detected tech stack."
                           else
                             "GUIDELINES (follow these conventions):\n#{guidelines[0, 30_000]}"
                           end

      image_guidance = if has_images
                         <<~IMG
                           VISUAL REFERENCES:
                           You have been provided with #{images.count} reference image(s) (screenshots, mocks, designs).
                           IMPORTANT: View each image using the Read tool BEFORE creating your feature breakdown.
                           Use these images to understand:
                           - The desired UI layout and visual design
                           - Component structure and hierarchy
                           - User interaction patterns
                           - Color schemes, typography, and spacing

                         IMG
                       else
                         ""
                       end

      context_section = if context.empty?
                           ""
                         else
                           <<~CTX
                             CODEBASE EXPLORATION SUMMARY:
                             (This is a focused summary of the codebase relevant to your goal, generated by exploring with Glob/Grep/Read)

                             #{context}
                           CTX
                         end

      <<~PROMPT
        You are a software architect. Break this goal into features that form a DEPENDENCY GRAPH (DAG) for parallel execution.

        CRITICAL: Your response must be ONLY a JSON code block. No explanation, no markdown text, just:
        ```json
        {...your JSON here...}
        ```

        GOAL:
        #{goal}

        #{image_guidance}#{context_section}

        DETECTED TECH STACK:
        #{stack_description.empty? ? "Unable to detect tech stack. Analyze the codebase structure to determine appropriate architecture." : stack_description}

        #{guidelines_section}

        YOUR TASK:
        1. Based on the detected tech stack, determine appropriate LAYER TYPES for this codebase.
           - Layer types should reflect the natural architecture of this tech stack
           - Use terminology appropriate to the detected stack (e.g., "model" for ORM entities,
             "api_route" for REST endpoints, "resolver" for GraphQL, "handler" for Go, etc.)
           - Common layer types include: database, model, service, api/controller, component, test, integration
           - You may define custom layer types as needed for this specific tech stack

        2. Decompose the goal into features using the layer types you've determined.

        REQUIRED JSON FORMAT:
        {
          "detected_architecture": {
            "description": "Brief description of the architecture based on tech stack",
            "layer_types": [
              {
                "name": "layer_type_name",
                "description": "What this layer type handles",
                "typical_paths": ["src/models/", "models/"]
              }
            ]
          },
          "features": [
            {
              "id": "feature_semantic_name",  # Use semantic names like "feature_user_auth", "feature_athena_client", NOT "feature_001"
              "name": "Feature Name",
              "description": "What this feature does",
              "depends_on": ["feature_yyy"],
              "existing_dependencies": [
                {
                  "file": "path/to/dependency.ext",
                  "type": "model",
                  "description": "Why this dependency is needed"
                }
              ],
              "layers": [
                {
                  "type": "layer_type_name",
                  "operation": "create",
                  "description": "What this layer does",
                  "files": ["path/to/file.ext"]
                }
              ],
              "success_criteria": ["User can do X", "Y is displayed correctly"],
              "test_steps": [
                {"action": "navigate", "url": "/path"},
                {"action": "click", "selector": "button:has-text('Action')"},
                {"action": "assert", "selector": "text=Expected", "visible": true}
              ]
            }
          ]
        }

        IMPORTANT:
        - Feature IDs MUST be semantic and descriptive like "feature_athena_client", "feature_user_auth", "feature_api_config"
          Do NOT use sequential numbers like "feature_001", "feature_002". The ID should clearly indicate what the feature does.
        - Use "operation": "create" for NEW files that don't exist yet
        - Use "operation": "edit" for EXISTING files that need modification
        #{has_existing_code ? "- The codebase analysis above shows what already exists - use it!" : "- This appears to be a new project, most operations will be 'create'"}
        - List files you depend on in "existing_dependencies" (files that must exist)
        - Layers execute in order within a feature
        - Features can run in parallel if no depends_on relationship
        - Create 3-12 focused features
        - Each layer should list specific files with correct paths for this tech stack
        - Follow existing patterns and conventions from the guidelines and codebase

        RESPOND WITH ONLY THE JSON CODE BLOCK.
      PROMPT
    end

    def validate_features(data)
      raise Error, "No features array in response" unless data["features"].is_a?(Array)
      raise Error, "No features defined" if data["features"].empty?

      data["features"].each do |feature|
        raise Error, "Feature missing id" unless feature["id"]
        raise Error, "Feature missing name" unless feature["name"]
        raise Error, "Feature missing layers" unless feature["layers"]
      end
    end

    def save_features(data)
      File.write(@config.features_file, JSON.pretty_generate(data))
      logger.ok("Features saved to #{@config.features_file}")
    end

    def log_features_summary(data)
      features = data["features"]

      # Handle both old format (hash layers) and new format (array layers)
      total_tasks = features.sum do |f|
        layers = f["layers"]
        if layers.is_a?(Array)
          layers.count
        else
          layers.values.flatten.count
        end
      end

      logger.ok("Decomposed into #{features.count} features with #{total_tasks} total layers")
      logger.info("")
      logger.info("Features identified:")

      features.each do |feature|
        deps = feature["depends_on"]&.any? ? " (depends: #{feature["depends_on"].join(", ")})" : ""
        existing = feature["existing_dependencies"]&.any? ? " [incremental]" : ""
        logger.detail("• #{feature["name"]} (#{feature["id"]})#{deps}#{existing}")
      end
    end

    # Convert a feature hash to an IncrementalFeature object
    def convert_to_incremental_feature(feature_hash)
      feature = IncrementalFeature.new(
        id: feature_hash["id"],
        name: feature_hash["name"],
        description: feature_hash["description"]
      )

      # Add feature dependencies
      feature_hash["depends_on"]&.each do |dep_id|
        feature.depends_on(dep_id)
      end

      # Add existing dependencies
      feature_hash["existing_dependencies"]&.each do |dep|
        feature.depends_on_existing(
          file_path: dep["file"],
          type: (dep["type"] || "source").to_sym,
          description: dep["description"]
        )
      end

      # Convert layers
      layers = feature_hash["layers"]
      if layers.is_a?(Array)
        # New format - array of layer objects
        layers.each_with_index do |layer, idx|
          depends_on = idx > 0 ? [idx - 1] : []
          feature.add_layer(
            type: layer["type"].to_sym,
            files: layer["files"] || [],
            description: layer["description"],
            depends_on: depends_on,
            operation: (layer["operation"] || "create").to_sym
          )
        end
      else
        # Legacy format - hash with numbered keys
        convert_legacy_layers(feature, layers)
      end

      feature
    end

    # Convert legacy numbered layers to new format
    def convert_legacy_layers(feature, layers_hash)
      sorted_keys = layers_hash.keys.sort_by { |k| k.to_i }

      sorted_keys.each_with_index do |key, idx|
        tasks = layers_hash[key]
        tasks = [tasks] unless tasks.is_a?(Array)

        layer_type = LAYER_TYPE_MAP[key.to_s] || :custom
        depends_on = idx > 0 ? [idx - 1] : []

        feature.add_layer(
          type: layer_type,
          files: [],
          description: tasks.join("; "),
          depends_on: depends_on,
          operation: :create
        )
      end
    end
  end
end

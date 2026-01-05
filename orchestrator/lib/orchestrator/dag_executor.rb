# frozen_string_literal: true

require 'digest'

module Orchestrator
  # DAG executor for incremental mode
  # Supports both new features and existing code as dependencies
  # Now includes:
  # - Semantic validation after each layer
  # - Progressive context building (layer outputs passed to dependent layers)
  # - Confidence scoring and tracking
  class DagExecutor
    attr_reader :features, :existing_nodes, :logger, :config, :missing_dependencies

    # Node types in the DAG
    NODE_TYPES = %i[feature layer existing].freeze

    # Confidence threshold below which we log warnings
    LOW_CONFIDENCE_THRESHOLD = 0.7

    def initialize(features:, workspace: nil)
      @features = features  # Array of IncrementalFeature
      @workspace = workspace || Orchestrator.config.workspace
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @existing_nodes = {}  # Cache of validated existing code
      @completed = Set.new
      @failed = Set.new
      @node_status = {}
      @layer_outputs = {}  # Cache of layer outputs for progressive context
      @feature_layer_outputs = {}  # Track all outputs per feature for red team
      @missing_dependencies = []  # Track missing deps that need to be created
      @validator = LayerValidator.new(workspace: @workspace)
      @critic = @config.enable_layer_critic ? LayerCritic.new(workspace: @workspace) : nil
      @red_team = @config.enable_red_team ? RedTeam.new(workspace: @workspace) : nil
    end

    # Build the full DAG including existing code nodes
    def build_dag
      nodes = []
      edges = []

      # First, add all existing code dependencies as nodes
      @features.each do |feature|
        feature.existing_dependencies.each do |dep|
          node_id = "existing:#{dep.file_path}"
          unless nodes.any? { |n| n[:id] == node_id }
            nodes << {
              id: node_id,
              type: :existing,
              file_path: dep.file_path,
              dep_type: dep.type,
              status: validate_existing(dep) ? :validated : :missing
            }
          end
        end
      end

      # Add feature layer nodes
      @features.each do |feature|
        feature.layers.layers.each_with_index do |layer, layer_idx|
          node_id = "#{feature.id}:#{layer_idx}"
          nodes << {
            id: node_id,
            type: :layer,
            feature_id: feature.id,
            feature_name: feature.name,
            layer_idx: layer_idx,
            layer_name: layer.name,
            layer_type: layer.type,
            operation: layer.operation,
            files: layer.files,
            status: :pending
          }

          # Edge: previous layer of same feature -> this layer
          if layer_idx > 0
            edges << {
              from: "#{feature.id}:#{layer_idx - 1}",
              to: node_id,
              type: :layer_sequence
            }
          end

          # Edges: layer's internal dependencies
          layer.depends_on.each do |dep_layer_idx|
            edges << {
              from: "#{feature.id}:#{dep_layer_idx}",
              to: node_id,
              type: :layer_dependency
            }
          end
        end

        # Edges: feature dependencies (first layer depends on last layer of dependency)
        feature.dependencies.each do |dep_feature_id|
          dep_feature = @features.find { |f| f.id == dep_feature_id }
          next unless dep_feature

          dep_last_layer = dep_feature.layers.layers.length - 1
          edges << {
            from: "#{dep_feature_id}:#{dep_last_layer}",
            to: "#{feature.id}:0",
            type: :feature_dependency
          }
        end

        # Edges: existing code dependencies -> first layer
        feature.existing_dependencies.each do |dep|
          edges << {
            from: "existing:#{dep.file_path}",
            to: "#{feature.id}:0",
            type: :existing_dependency
          }
        end
      end

      { nodes: nodes, edges: edges }
    end

    # Validate an existing code dependency
    def validate_existing(dep)
      full_path = File.join(@workspace, dep.file_path)
      exists = File.exist?(full_path)
      dep.validate!(@workspace)

      if exists
        # Handle directories differently from files
        content_hash = if File.directory?(full_path)
          # For directories, hash the list of files
          files = Dir.glob(File.join(full_path, '**/*')).select { |f| File.file?(f) }.sort
          Digest::MD5.hexdigest(files.join("\n"))
        else
          Digest::MD5.file(full_path).hexdigest
        end

        @existing_nodes[dep.file_path] = {
          validated: true,
          content_hash: content_hash
        }
        logger.detail("Validated existing: #{dep.file_path}")
      else
        logger.warn("Missing existing dependency: #{dep.file_path}")
      end

      exists
    end

    # Execute the DAG
    def execute(guidelines: nil)
      dag = build_dag
      @dag_nodes = dag[:nodes]
      @dag_edges = dag[:edges]

      # Validate all existing dependencies first
      existing_nodes = @dag_nodes.select { |n| n[:type] == :existing }
      missing = existing_nodes.select { |n| n[:status] == :missing }

      if missing.any?
        logger.warn("Missing existing dependencies (will be created as needed):")
        missing.each { |n| logger.warn("  - #{n[:file_path]}") }
        # Store missing deps so build prompts can include them
        @missing_dependencies = missing.map { |n| n[:file_path] }
      else
        @missing_dependencies = []
      end

      # Mark existing nodes as completed (including missing ones - they'll be created)
      existing_nodes.each { |n| @completed.add(n[:id]) }

      # Load previously completed layers from state file (resume support)
      load_completed_from_state

      # Execute layer nodes in dependency order
      layer_nodes = @dag_nodes.select { |n| n[:type] == :layer }

      loop do
        # Find nodes ready to execute
        ready = layer_nodes.select { |n| ready_to_execute?(n) }
        break if ready.empty?

        # Execute ready nodes (could parallelize here)
        ready.each do |node|
          success = execute_node(node, guidelines)
          if success
            @completed.add(node[:id])
            node[:status] = :completed
            # Persist to state file for UI visibility
            persist_layer_completion(node)
          else
            @failed.add(node[:id])
            node[:status] = :failed
            logger.error("Node failed: #{node[:id]}")
          end
        end

        # Check for deadlock
        remaining = layer_nodes.reject { |n| @completed.include?(n[:id]) || @failed.include?(n[:id]) }
        if remaining.any? && ready.empty?
          logger.error("Deadlock detected - no nodes ready but #{remaining.count} remaining")
          return false
        end
      end

      @failed.empty?
    end

    # Check if a node is ready to execute
    def ready_to_execute?(node)
      return false if @completed.include?(node[:id]) || @failed.include?(node[:id])

      # Get all incoming edges
      incoming = @dag_edges.select { |e| e[:to] == node[:id] }

      # All source nodes must be completed
      incoming.all? { |e| @completed.include?(e[:from]) }
    end

    # Execute a single node
    def execute_node(node, guidelines)
      feature = @features.find { |f| f.id == node[:feature_id] }
      return false unless feature

      layer = feature.layers.layers[node[:layer_idx]]
      return false unless layer

      logger.info("Executing: #{feature.name} / #{layer.name}")

      # Build context including existing dependencies AND previous layer outputs
      context = build_execution_context(feature, layer)

      # Build progressive context from previous layers
      previous_layer_context = build_previous_layer_context(feature, node[:layer_idx])

      # Use Claude to generate changes
      builder = Builder.new(workspace: @workspace)
      result = builder.build_layer_with_output(
        feature: feature,
        layer: layer,
        context: context,
        guidelines: guidelines,
        previous_layer_context: previous_layer_context
      )

      return false unless result[:success]

      # Parse layer output
      layer_output = result[:layer_output]

      # Run semantic validation
      validation_result = @validator.validate(layer, files_modified: layer_output.files_modified)

      # Update layer output with validation results
      layer_output.validation_errors = validation_result.errors
      layer_output.validation_warnings = validation_result.warnings

      # Store layer output for dependent layers
      store_layer_output(feature.id, node[:layer_idx], layer_output)

      # Track low confidence
      if layer_output.low_confidence?
        logger.warn("Low confidence (#{(layer_output.confidence * 100).round}%) for #{feature.name}/#{layer.name}")
        layer_output.concerns.each { |c| logger.detail("  Concern: #{c}") }
        Orchestrator.state.mark_low_confidence(feature.id, node[:layer_idx], layer_output.confidence)
      end

      # Log validation warnings
      validation_result.warnings.each { |w| logger.warn("  Validation: #{w}") }

      # Validation errors are fatal
      if validation_result.failed?
        logger.error("Layer validation failed!")
        validation_result.errors.each { |e| logger.error("  #{e}") }
        return false
      end

      # Run Layer Critic if enabled
      if @critic
        critic_result = @critic.critique(
          feature: feature,
          layer: layer,
          layer_output: layer_output
        )

        if critic_result.rejected? && @config.layer_critic_retry_on_reject
          logger.warn("Critic rejected layer - attempting rebuild with feedback...")

          # Generate feedback and retry
          feedback = @critic.generate_fix_feedback(critic_result)
          retry_result = retry_layer_with_feedback(
            feature: feature,
            layer: layer,
            node: node,
            guidelines: guidelines,
            feedback: feedback
          )

          return retry_result
        elsif critic_result.rejected?
          logger.error("Critic rejected layer (retry disabled)")
          return false
        end
        # CONCERNS or APPROVE - continue
      end

      # Track layer output for feature-level red team analysis
      track_feature_layer_output(feature.id, layer_output)

      # Check if feature is complete and run red team
      if @red_team && feature_complete?(feature)
        run_red_team_for_feature(feature)
      end

      true
    rescue StandardError => e
      logger.error("Execution failed: #{e.message}")
      logger.error(e.backtrace.first(3).join("\n"))
      false
    end

    # Retry a layer with critic feedback
    def retry_layer_with_feedback(feature:, layer:, node:, guidelines:, feedback:)
      logger.info("Rebuilding: #{feature.name} / #{layer.name} with critic feedback")

      context = build_execution_context(feature, layer)
      previous_layer_context = build_previous_layer_context(feature, node[:layer_idx])

      # Add critic feedback to context
      context_with_feedback = "#{context}\n\n## CRITIC FEEDBACK (from previous attempt)\n\n#{feedback}"

      builder = Builder.new(workspace: @workspace)
      result = builder.build_layer_with_output(
        feature: feature,
        layer: layer,
        context: context_with_feedback,
        guidelines: guidelines,
        previous_layer_context: previous_layer_context
      )

      return false unless result[:success]

      layer_output = result[:layer_output]

      # Re-run validation
      validation_result = @validator.validate(layer, files_modified: layer_output.files_modified)
      layer_output.validation_errors = validation_result.errors
      layer_output.validation_warnings = validation_result.warnings

      if validation_result.failed?
        logger.error("Retry validation failed!")
        return false
      end

      # Store output
      store_layer_output(feature.id, node[:layer_idx], layer_output)
      track_feature_layer_output(feature.id, layer_output)

      true
    end

    # Track layer output for red team analysis
    def track_feature_layer_output(feature_id, layer_output)
      @feature_layer_outputs[feature_id] ||= []
      @feature_layer_outputs[feature_id] << layer_output
    end

    # Check if all layers of a feature are complete
    def feature_complete?(feature)
      total_layers = feature.layers.layers.length
      completed_for_feature = @feature_layer_outputs[feature.id]&.length || 0
      completed_for_feature >= total_layers
    end

    # Run red team analysis for a completed feature
    def run_red_team_for_feature(feature)
      layer_outputs = @feature_layer_outputs[feature.id] || []
      return if layer_outputs.empty?

      result = @red_team.analyze(feature: feature, layer_outputs: layer_outputs)

      # Store result in state
      Orchestrator.state["red_team_results"] ||= {}
      Orchestrator.state["red_team_results"][feature.id] = {
        risk_level: result.risk_level.to_s,
        vulnerability_count: result.vulnerabilities.count,
        recommendation: result.recommendation.to_s,
        summary: result.summary
      }
      Orchestrator.state.save

      # Block on critical if configured
      if @config.red_team_block_on_critical && result.has_critical?
        logger.error("Red Team found critical vulnerabilities in #{feature.name}!")
        logger.error("Feature flagged for security review before deployment.")
      end
    end

    # Store layer output for progressive context building
    def store_layer_output(feature_id, layer_idx, layer_output)
      @layer_outputs[feature_id] ||= {}
      @layer_outputs[feature_id][layer_idx] = layer_output

      # Also persist to state file
      Orchestrator.state.store_layer_output(feature_id, layer_idx, layer_output.to_h)
    end

    # Get layer output from cache or state
    def get_layer_output(feature_id, layer_idx)
      # Try cache first
      cached = @layer_outputs.dig(feature_id, layer_idx)
      return cached if cached

      # Try state file
      stored = Orchestrator.state.get_layer_output(feature_id, layer_idx)
      return nil unless stored

      # Reconstruct and cache
      output = LayerOutput.from_h(stored)
      @layer_outputs[feature_id] ||= {}
      @layer_outputs[feature_id][layer_idx] = output
      output
    end

    # Build context from previous layers in this feature
    def build_previous_layer_context(feature, current_layer_idx)
      return "No previous layers." if current_layer_idx == 0

      parts = ["Context from previous layers in this feature:\n"]

      (0...current_layer_idx).each do |idx|
        layer_output = get_layer_output(feature.id, idx)
        next unless layer_output

        parts << layer_output.to_context_string
        parts << ""
      end

      return "No previous layer outputs available." if parts.length == 1

      parts.join("\n")
    end

    # Build context for executing a layer
    def build_execution_context(feature, layer)
      context_parts = []

      # Feature info
      context_parts << "FEATURE: #{feature.name}"
      context_parts << "DESCRIPTION: #{feature.description}" if feature.description
      context_parts << "LAYER: #{layer.name} (#{layer.type})"
      context_parts << "OPERATION: #{layer.operation}"

      # Existing dependencies context
      if feature.existing_dependencies.any?
        context_parts << "\nEXISTING CODE DEPENDENCIES:"
        feature.existing_dependencies.each do |dep|
          context_parts << "- #{dep.file_path} (#{dep.type})"

          # Include actual file content for context
          full_path = File.join(@workspace, dep.file_path)
          if File.exist?(full_path)
            content = File.read(full_path)
            # Truncate if too long
            if content.length > 2000
              content = content[0..2000] + "\n... [truncated]"
            end
            context_parts << "```\n#{content}\n```"
          end
        end
      end

      # Files to create/edit
      if layer.files.any?
        context_parts << "\nFILES TO #{layer.operation.to_s.upcase}:"
        layer.files.each { |f| context_parts << "- #{f}" }
      end

      context_parts.join("\n")
    end

    # Load previously completed layers from state file for resume support
    def load_completed_from_state
      state = Orchestrator.state
      completed_layers = state.completed_layers || {}
      skipped_count = 0

      completed_layers.each do |feature_id, layer_indices|
        layer_indices.each do |layer_idx|
          node_id = "#{feature_id}:#{layer_idx}"

          # Find the node and mark it as completed
          node = @dag_nodes.find { |n| n[:id] == node_id }
          if node
            @completed.add(node_id)
            node[:status] = :completed
            skipped_count += 1
          end
        end
      end

      if skipped_count > 0
        logger.info("Resuming: Skipping #{skipped_count} already-completed layers")
      end
    rescue StandardError => e
      logger.warn("Failed to load completed state: #{e.message}")
    end

    # Persist layer completion to state file for UI visibility
    def persist_layer_completion(node)
      return unless node[:type] == :layer

      state = Orchestrator.state
      feature_id = node[:feature_id]
      layer_idx = node[:layer_idx]

      state.mark_layer_completed(feature_id, layer_idx)

      # Check if all layers of this feature are complete
      feature = @features.find { |f| f.id == feature_id }
      if feature
        total_layers = feature.layers.layers.length
        completed_layers = state.completed_layers[feature_id] || []
        if completed_layers.length >= total_layers
          state.mark_feature_completed(feature_id)
        end
      end
    rescue StandardError => e
      logger.warn("Failed to persist layer completion: #{e.message}")
    end

    # Get current status
    def status
      {
        total_nodes: @dag_nodes&.count || 0,
        completed: @completed.count,
        failed: @failed.count,
        pending: (@dag_nodes&.count || 0) - @completed.count - @failed.count
      }
    end

    # Export DAG for visualization
    def to_visualization_format
      dag = build_dag

      {
        nodes: dag[:nodes].map do |n|
          {
            id: n[:id],
            type: n[:type],
            label: n[:type] == :existing ? File.basename(n[:file_path]) : "#{n[:feature_name]}:#{n[:layer_name]}",
            status: n[:status],
            feature_id: n[:feature_id],
            layer_idx: n[:layer_idx]
          }
        end,
        edges: dag[:edges].map do |e|
          {
            from: e[:from],
            to: e[:to],
            type: e[:type]
          }
        end
      }
    end
  end
end

# frozen_string_literal: true

module Orchestrator
  # Adversarial architecture review agent
  # Runs after feature decomposition to catch design issues before building
  class ArchitectureSkeptic
    attr_reader :logger, :config, :claude

    # Review result structure
    ReviewResult = Struct.new(
      :verdict,            # :approve, :needs_revision, :reject
      :confidence,         # 0.0-1.0
      :concerns,           # Array of Concern structs
      :missing_features,   # Array of suggested features
      :revised_dependencies,
      :summary,
      :recommendation,     # :proceed, :revise_and_resubmit, :major_rework_needed
      keyword_init: true
    ) do
      def approved?
        verdict == :approve
      end

      def needs_revision?
        verdict == :needs_revision
      end

      def rejected?
        verdict == :reject
      end

      def blockers
        concerns.select { |c| c.severity == :blocker }
      end

      def major_concerns
        concerns.select { |c| c.severity == :major }
      end
    end

    # Individual architectural concern
    Concern = Struct.new(
      :id,
      :type,              # :missing_feature, :scope_creep, :wrong_dependency, etc.
      :severity,          # :blocker, :major, :minor
      :affected_features,
      :problem,
      :impact,
      :recommendation,
      keyword_init: true
    )

    # Suggested missing feature
    MissingFeature = Struct.new(
      :name,
      :description,
      :rationale,
      :suggested_position,
      keyword_init: true
    )

    # Revised dependency suggestion
    RevisedDependency = Struct.new(
      :feature_id,
      :should_depend_on,
      :reason,
      keyword_init: true
    )

    def initialize
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @claude = Claude.new(timeout: 300)  # Uses default opus for thorough architectural review
      @prompt_template = load_prompt_template
    end

    # Review feature decomposition
    # @param goal [String] the original goal
    # @param features_data [Hash] the decomposed features JSON
    # @param codebase_analysis [CodebaseAnalysis] analysis of existing code (optional)
    # @return [ReviewResult]
    def review(goal:, features_data:, codebase_analysis: nil)
      logger.info("Running architecture review...")

      # Build the prompt
      prompt = build_prompt(goal, features_data, codebase_analysis)

      # Call Claude
      response = @claude.call(prompt)

      # Parse the result
      result = parse_response(response)

      # Log the result
      log_result(result)

      result
    rescue StandardError => e
      logger.error("Architecture review failed: #{e.message}")
      # Return a cautious result on error
      ReviewResult.new(
        verdict: :needs_revision,
        confidence: 0.5,
        concerns: [Concern.new(
          id: "ARCH-ERR",
          type: :feasibility,
          severity: :major,
          affected_features: [],
          problem: "Architecture review agent failed: #{e.message}",
          impact: "Could not verify architecture quality",
          recommendation: "Manual architecture review recommended"
        )],
        missing_features: [],
        revised_dependencies: [],
        summary: "Architecture review encountered an error. Manual review recommended.",
        recommendation: :revise_and_resubmit
      )
    end

    # Apply revisions to features data based on review
    # @param features_data [Hash] original features JSON
    # @param result [ReviewResult] the review result
    # @return [Hash] revised features JSON
    def apply_revisions(features_data, result)
      return features_data if result.approved?

      revised = deep_dup(features_data)

      # Apply dependency revisions
      result.revised_dependencies.each do |rev|
        feature = revised["features"].find { |f| f["id"] == rev.feature_id }
        next unless feature

        feature["depends_on"] = rev.should_depend_on
      end

      # Add suggested features (as stubs for the decomposer to fill in)
      result.missing_features.each do |mf|
        # Create a stub feature with semantic ID
        semantic_id = mf.name.downcase.gsub(/[^a-z0-9]+/, '_').gsub(/^_|_$/, '')
        stub = {
          "id" => "feature_#{semantic_id}",
          "name" => mf.name,
          "description" => mf.description,
          "depends_on" => [],
          "layers" => [],
          "_skeptic_suggested" => true,
          "_rationale" => mf.rationale
        }
        revised["features"] << stub
      end

      revised
    end

    private

    def load_prompt_template
      template_path = File.join(Orchestrator.root, "lib/orchestrator/prompts/architecture_skeptic.md")
      File.read(template_path)
    end

    def build_prompt(goal, features_data, codebase_analysis)
      # Format features as readable JSON
      features_json = JSON.pretty_generate(features_data)

      # Format codebase analysis
      codebase_info = if codebase_analysis
                        format_codebase_analysis(codebase_analysis)
                      else
                        "No existing codebase (greenfield project)"
                      end

      # Substitute template variables
      prompt = @prompt_template.dup
      prompt.gsub!("{{GOAL}}", goal)
      prompt.gsub!("{{FEATURES_JSON}}", features_json)
      prompt.gsub!("{{CODEBASE_ANALYSIS}}", codebase_info)

      prompt
    end

    def format_codebase_analysis(analysis)
      parts = []

      if analysis.structure
        parts << "**File Types**: #{analysis.structure[:file_counts]&.map { |k, v| "#{k}(#{v})" }&.join(", ")}"
      end

      if analysis.patterns
        parts << "**Backend Patterns**: #{analysis.patterns[:backend]&.keys&.join(", ")}"
        parts << "**Frontend Patterns**: #{analysis.patterns[:frontend]&.keys&.join(", ")}"
      end

      if analysis.entry_points
        routes = analysis.entry_points[:routes]&.take(5)&.map { |r| r[:path] || r[:name] }&.join(", ")
        parts << "**Existing Routes**: #{routes}" if routes
      end

      if analysis.conventions
        analysis.conventions.each do |category, convs|
          convs.each do |k, v|
            parts << "**Convention (#{category}/#{k})**: #{v}"
          end
        end
      end

      parts.empty? ? "No analysis available" : parts.join("\n")
    end

    def parse_response(response)
      result = ReviewResult.new(
        verdict: :approve,
        confidence: 1.0,
        concerns: [],
        missing_features: [],
        revised_dependencies: [],
        summary: "",
        recommendation: :proceed
      )

      # Extract the ARCHITECTURE_REVIEW block
      if response =~ /ARCHITECTURE_REVIEW:(.*?)(?:```\s*$|$)/m
        result_block = ::Regexp.last_match(1)

        # Parse verdict
        if result_block =~ /verdict:\s*(\w+)/i
          verdict_str = ::Regexp.last_match(1).downcase
          result.verdict = case verdict_str
                           when "approve" then :approve
                           when "needs_revision" then :needs_revision
                           when "reject" then :reject
                           else :needs_revision
                           end
        end

        # Parse confidence
        if result_block =~ /confidence:\s*([\d.]+)/i
          result.confidence = ::Regexp.last_match(1).to_f
        end

        # Parse summary
        if result_block =~ /summary:\s*\|?\s*\n?((?:.*?\n?)+?)(?=\nrecommendation:|$)/im
          result.summary = ::Regexp.last_match(1).strip.gsub(/^\s+/, "")
        elsif result_block =~ /summary:\s*(.+?)(?=\n\w+:|$)/im
          result.summary = ::Regexp.last_match(1).strip
        end

        # Parse recommendation
        if result_block =~ /recommendation:\s*(\w+)/i
          rec_str = ::Regexp.last_match(1).downcase.tr("-", "_")
          result.recommendation = case rec_str
                                  when "proceed" then :proceed
                                  when "revise_and_resubmit" then :revise_and_resubmit
                                  when "major_rework_needed" then :major_rework_needed
                                  else :revise_and_resubmit
                                  end
        end

        # Parse concerns
        result.concerns = parse_concerns(result_block)

        # Parse missing features
        result.missing_features = parse_missing_features(result_block)

        # Parse revised dependencies
        result.revised_dependencies = parse_revised_dependencies(result_block)
      else
        # No structured output
        if response.downcase.include?("reject") || response.downcase.include?("blocker")
          result.verdict = :reject
          result.recommendation = :major_rework_needed
        elsif response.downcase.include?("revision") || response.downcase.include?("concern")
          result.verdict = :needs_revision
          result.recommendation = :revise_and_resubmit
        end
        result.summary = "Unstructured architecture review - manual review needed"
        result.confidence = 0.5
      end

      result
    end

    def parse_concerns(result_block)
      concerns = []

      # Find concerns section and split by ID pattern
      return concerns unless result_block =~ /concerns:\s*\n/i

      concern_blocks = result_block.split(/(?=\s+-\s*id:\s*ARCH-)/i)

      concern_blocks.each do |block|
        next unless block =~ /id:\s*(ARCH-\d+)/i

        concern = Concern.new(id: ::Regexp.last_match(1))

        concern.type = parse_field(block, :type)&.downcase&.to_sym
        concern.severity = parse_field(block, :severity)&.downcase&.to_sym || :major
        concern.problem = parse_field(block, :problem)
        concern.impact = parse_field(block, :impact)
        concern.recommendation = parse_field(block, :recommendation)

        # Parse affected_features list
        if block =~ /affected_features:\s*\n((?:\s+-\s*.+\n?)+)/i
          features_section = ::Regexp.last_match(1)
          concern.affected_features = features_section.scan(/-\s*(\S+)/).flatten
        else
          concern.affected_features = []
        end

        concerns << concern if concern.problem
      end

      concerns
    end

    def parse_missing_features(result_block)
      features = []

      return features unless result_block =~ /missing_features:\s*\n/i

      # Find the section between missing_features and the next top-level key
      if result_block =~ /missing_features:\s*\n(.*?)(?=\n\w+:|$)/m
        section = ::Regexp.last_match(1)

        # Split by feature entries
        feature_blocks = section.split(/(?=\s+-\s*name:)/i)

        feature_blocks.each do |block|
          next unless block =~ /name:\s*(.+)/i

          feature = MissingFeature.new(
            name: ::Regexp.last_match(1).strip,
            description: parse_field(block, :description),
            rationale: parse_field(block, :rationale),
            suggested_position: parse_field(block, :suggested_position)
          )

          features << feature if feature.name
        end
      end

      features
    end

    def parse_revised_dependencies(result_block)
      revisions = []

      return revisions unless result_block =~ /revised_dependencies:\s*\n/i

      if result_block =~ /revised_dependencies:\s*\n(.*?)(?=\n\w+:|$)/m
        section = ::Regexp.last_match(1)

        # Split by feature_id entries
        revision_blocks = section.split(/(?=\s+-\s*feature_id:)/i)

        revision_blocks.each do |block|
          next unless block =~ /feature_id:\s*(\S+)/i

          revision = RevisedDependency.new(
            feature_id: ::Regexp.last_match(1).strip,
            reason: parse_field(block, :reason)
          )

          # Parse should_depend_on list
          if block =~ /should_depend_on:\s*\n((?:\s+-\s*.+\n?)+)/i
            deps_section = ::Regexp.last_match(1)
            revision.should_depend_on = deps_section.scan(/-\s*(\S+)/).flatten
          else
            revision.should_depend_on = []
          end

          revisions << revision if revision.feature_id
        end
      end

      revisions
    end

    def parse_field(block, field_name)
      if block =~ /#{field_name}:\s*(.+?)(?=\n\s*\w+:|$)/im
        ::Regexp.last_match(1).strip
      end
    end

    def log_result(result)
      case result.verdict
      when :approve
        logger.ok("Architecture Review: APPROVED (#{(result.confidence * 100).round}% confident)")
      when :needs_revision
        logger.warn("Architecture Review: NEEDS REVISION")
        logger.warn("  #{result.concerns.count} concerns, #{result.missing_features.count} missing features")
      when :reject
        logger.error("Architecture Review: REJECTED")
        logger.error("  #{result.blockers.count} blocking issues found")
      end

      result.blockers.each do |concern|
        logger.error("  [BLOCKER] #{concern.id}: #{concern.problem}")
      end

      result.major_concerns.each do |concern|
        logger.warn("  [MAJOR] #{concern.id}: #{concern.problem}")
      end

      result.missing_features.each do |mf|
        logger.warn("  [MISSING] #{mf.name}: #{mf.rationale}")
      end

      logger.info("  Recommendation: #{result.recommendation.to_s.upcase.tr('_', ' ')}")
      logger.detail("  Summary: #{result.summary}") if result.summary && !result.summary.to_s.empty?
    end

    def deep_dup(obj)
      JSON.parse(JSON.generate(obj))
    end
  end
end

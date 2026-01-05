# frozen_string_literal: true

module Orchestrator
  # Adversarial critic agent that reviews layer implementations
  # Runs after layer completion to catch issues before they compound
  class LayerCritic
    attr_reader :workspace, :logger, :config, :claude

    # Critic result structure
    CriticResult = Struct.new(
      :verdict,      # :approve, :concerns, :reject
      :confidence,   # 0.0-1.0
      :issues,       # Array of Issue structs
      :summary,
      :recommendation,
      keyword_init: true
    ) do
      def approved?
        verdict == :approve
      end

      def rejected?
        verdict == :reject
      end

      def has_concerns?
        verdict == :concerns
      end

      def blocking_issues
        issues.select { |i| %i[critical major].include?(i.severity) }
      end

      def critical_issues
        issues.select { |i| i.severity == :critical }
      end
    end

    # Individual issue found by critic
    Issue = Struct.new(
      :severity,      # :critical, :major, :minor
      :category,      # :functional, :integration, :security, :data, :performance, :style
      :file,
      :line,
      :problem,
      :impact,
      :suggested_fix,
      keyword_init: true
    )

    def initialize(workspace:)
      @workspace = workspace
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @claude = Claude.new(timeout: 180)  # Uses default opus for thorough layer critique
      @prompt_template = load_prompt_template
    end

    # Critique a completed layer
    # @param feature [IncrementalFeature] the feature being built
    # @param layer [LayerDefinition::Layer] the layer that was built
    # @param layer_output [LayerOutput] the output from the builder
    # @return [CriticResult]
    def critique(feature:, layer:, layer_output:)
      logger.info("Running critic for #{feature.name}/#{layer.name}...")

      # Build the prompt
      prompt = build_prompt(feature, layer, layer_output)

      # Call Claude
      response = @claude.call(prompt)

      # Parse the result
      result = parse_response(response)

      # Log the result
      log_result(result, feature, layer)

      result
    rescue StandardError => e
      logger.error("Critic failed: #{e.message}")
      # Return a permissive result on error - don't block on critic failures
      CriticResult.new(
        verdict: :concerns,
        confidence: 0.5,
        issues: [Issue.new(
          severity: :minor,
          category: :functional,
          problem: "Critic agent failed: #{e.message}",
          impact: "Could not verify layer quality",
          suggested_fix: "Manual review recommended"
        )],
        summary: "Critic agent encountered an error",
        recommendation: "Proceed with caution, manual review recommended"
      )
    end

    # Generate feedback for the builder to fix issues
    # @param result [CriticResult] the critic's findings
    # @return [String] formatted feedback for the builder
    def generate_fix_feedback(result)
      return nil if result.approved?

      parts = ["CRITIC FEEDBACK - Issues to address:\n"]

      result.blocking_issues.each_with_index do |issue, idx|
        parts << "#{idx + 1}. [#{issue.severity.to_s.upcase}] #{issue.problem}"
        parts << "   File: #{issue.file}#{issue.line ? ":#{issue.line}" : ""}"
        parts << "   Impact: #{issue.impact}" if issue.impact
        parts << "   Fix: #{issue.suggested_fix}" if issue.suggested_fix
        parts << ""
      end

      parts << "Please address these issues and regenerate the layer."
      parts.join("\n")
    end

    private

    def load_prompt_template
      template_path = File.join(Orchestrator.root, "lib/orchestrator/prompts/layer_critic.md")
      File.read(template_path)
    end

    def build_prompt(feature, layer, layer_output)
      # Load goal for context
      goal = @config.load_goal || "No goal specified"

      # Gather file contents
      files_content = build_files_content(layer_output.files_modified)

      # Build concerns string
      concerns_str = if layer_output.concerns.any?
                       layer_output.concerns.map { |c| "- #{c}" }.join("\n")
                     else
                       "None reported"
                     end

      # Substitute template variables
      prompt = @prompt_template.dup
      prompt.gsub!("{{GOAL}}", goal)
      prompt.gsub!("{{FEATURE_NAME}}", feature.name)
      prompt.gsub!("{{FEATURE_ID}}", feature.id)
      prompt.gsub!("{{FEATURE_DESCRIPTION}}", feature.description || "No description")
      prompt.gsub!("{{LAYER_INDEX}}", layer_output.layer_index.to_s)
      prompt.gsub!("{{LAYER_TYPE}}", layer.type.to_s)
      prompt.gsub!("{{LAYER_DESCRIPTION}}", layer.description || "No description")
      prompt.gsub!("{{BUILDER_CONFIDENCE}}", (layer_output.confidence * 100).round.to_s)
      prompt.gsub!("{{FILES_WITH_CONTENT}}", files_content)
      prompt.gsub!("{{BUILDER_SUMMARY}}", layer_output.summary || "No summary provided")
      prompt.gsub!("{{BUILDER_CONCERNS}}", concerns_str)

      prompt
    end

    def build_files_content(file_paths)
      parts = []

      file_paths.each do |path|
        full_path = File.join(@workspace, path)
        next unless File.exist?(full_path)

        content = File.read(full_path)
        # Add line numbers
        numbered_content = content.lines.each_with_index.map do |line, idx|
          "#{(idx + 1).to_s.rjust(4)}| #{line}"
        end.join

        parts << "### #{path}\n```\n#{numbered_content}```"
      end

      parts.empty? ? "No files to review" : parts.join("\n\n")
    end

    def parse_response(response)
      result = CriticResult.new(
        verdict: :approve,
        confidence: 1.0,
        issues: [],
        summary: "",
        recommendation: "Proceed"
      )

      # Extract the CRITIC_RESULT block
      if response =~ /CRITIC_RESULT:(.*?)(?:```|$)/m
        result_block = ::Regexp.last_match(1)

        # Parse verdict
        if result_block =~ /verdict:\s*(\w+)/i
          verdict_str = ::Regexp.last_match(1).downcase
          result.verdict = case verdict_str
                           when "approve" then :approve
                           when "concerns" then :concerns
                           when "reject" then :reject
                           else :concerns
                           end
        end

        # Parse confidence
        if result_block =~ /confidence:\s*([\d.]+)/i
          result.confidence = ::Regexp.last_match(1).to_f
        end

        # Parse summary
        if result_block =~ /summary:\s*(.+?)(?=\n\w+:|$)/im
          result.summary = ::Regexp.last_match(1).strip
        end

        # Parse recommendation
        if result_block =~ /recommendation:\s*(.+?)(?=\n\w+:|$)/im
          result.recommendation = ::Regexp.last_match(1).strip
        end

        # Parse issues (multi-line parsing)
        result.issues = parse_issues(result_block)
      else
        # No structured output - try to infer
        if response.downcase.include?("critical") || response.downcase.include?("reject")
          result.verdict = :reject
          result.confidence = 0.5
        elsif response.downcase.include?("concern") || response.downcase.include?("issue")
          result.verdict = :concerns
          result.confidence = 0.6
        end
        result.summary = "Unstructured critic response"
      end

      result
    end

    def parse_issues(result_block)
      issues = []

      # Find the issues section
      if result_block =~ /issues:\s*\n((?:\s+-.*\n?)+)/im
        issues_section = ::Regexp.last_match(1)

        # Parse each issue block
        current_issue = {}
        issues_section.lines.each do |line|
          line = line.strip
          next if line.empty?

          if line =~ /^-\s*severity:\s*(\w+)/i
            # Start of new issue
            issues << Issue.new(**current_issue) if current_issue[:severity]
            current_issue = { severity: ::Regexp.last_match(1).downcase.to_sym }
          elsif line =~ /^\s*category:\s*(\w+)/i
            current_issue[:category] = ::Regexp.last_match(1).downcase.to_sym
          elsif line =~ /^\s*file:\s*(.+)/i
            current_issue[:file] = ::Regexp.last_match(1).strip
          elsif line =~ /^\s*line:\s*(\d+)/i
            current_issue[:line] = ::Regexp.last_match(1).to_i
          elsif line =~ /^\s*problem:\s*(.+)/i
            current_issue[:problem] = ::Regexp.last_match(1).strip
          elsif line =~ /^\s*impact:\s*(.+)/i
            current_issue[:impact] = ::Regexp.last_match(1).strip
          elsif line =~ /^\s*suggested_fix:\s*(.+)/i
            current_issue[:suggested_fix] = ::Regexp.last_match(1).strip
          end
        end

        # Don't forget the last issue
        issues << Issue.new(**current_issue) if current_issue[:severity]
      end

      issues
    end

    def log_result(result, feature, layer)
      case result.verdict
      when :approve
        logger.ok("Critic: APPROVED (#{(result.confidence * 100).round}% confident)")
      when :concerns
        logger.warn("Critic: CONCERNS (#{result.issues.count} issues)")
        result.issues.each do |issue|
          logger.detail("  [#{issue.severity}] #{issue.problem}")
        end
      when :reject
        logger.error("Critic: REJECTED (#{result.critical_issues.count} critical issues)")
        result.blocking_issues.each do |issue|
          logger.error("  [#{issue.severity}] #{issue.problem}")
          logger.error("    Fix: #{issue.suggested_fix}") if issue.suggested_fix
        end
      end

      logger.detail("  Summary: #{result.summary}") if result.summary && !result.summary.to_s.empty?
    end
  end
end

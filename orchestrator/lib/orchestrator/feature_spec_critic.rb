# frozen_string_literal: true

module Orchestrator
  # Adversarial critic for feature specifications
  # Reviews specs after generation to catch issues before building
  class FeatureSpecCritic
    attr_reader :logger, :config, :claude

    # Critic result structure
    CriticResult = Struct.new(
      :verdict,           # :approve, :needs_improvement, :reject
      :confidence,        # 0.0-1.0
      :issues,            # Array of Issue structs
      :missing_sections,  # Array of MissingSection structs
      :improvements,      # Array of Improvement structs
      :summary,
      :recommendation,    # :proceed, :improve_and_proceed, :regenerate_spec
      keyword_init: true
    ) do
      def approved?
        verdict == :approve
      end

      def needs_improvement?
        verdict == :needs_improvement
      end

      def rejected?
        verdict == :reject
      end

      def blockers
        issues.select { |i| i.severity == :blocker }
      end

      def major_issues
        issues.select { |i| i.severity == :major }
      end

      def has_blockers?
        blockers.any?
      end
    end

    # Individual issue found in spec
    Issue = Struct.new(
      :id,
      :category,      # :completeness, :clarity, :testability, :consistency, :feasibility
      :severity,      # :blocker, :major, :minor
      :section,       # Which section of the spec
      :problem,
      :impact,
      :suggested_fix,
      keyword_init: true
    )

    # Missing section that should be added
    MissingSection = Struct.new(
      :section,
      :description,
      :suggested_content,
      keyword_init: true
    )

    # Improvement suggestion for existing content
    Improvement = Struct.new(
      :section,
      :current,
      :suggested,
      :reason,
      keyword_init: true
    )

    def initialize
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @claude = Claude.new(timeout: 180)  # Uses default opus for thorough spec critique
      @prompt_template = load_prompt_template
    end

    # Critique a feature specification
    # @param feature_data [Hash] the feature from decomposition
    # @param spec_content [String] the generated spec content
    # @return [CriticResult]
    def critique(feature_data:, spec_content:)
      feature_name = feature_data["name"] || feature_data[:name]
      logger.info("Reviewing spec for #{feature_name}...")

      # Build the prompt
      prompt = build_prompt(feature_data, spec_content)

      # Call Claude
      response = @claude.call(prompt)

      # Parse the result
      result = parse_response(response)

      # Log the result
      log_result(result, feature_name)

      result
    rescue StandardError => e
      logger.error("Spec critique failed: #{e.message}")
      # Return a cautious result on error
      CriticResult.new(
        verdict: :needs_improvement,
        confidence: 0.5,
        issues: [Issue.new(
          id: "SPEC-ERR",
          category: :feasibility,
          severity: :major,
          section: "N/A",
          problem: "Spec critic agent failed: #{e.message}",
          impact: "Could not verify spec quality",
          suggested_fix: "Manual spec review recommended"
        )],
        missing_sections: [],
        improvements: [],
        summary: "Spec critique encountered an error. Manual review recommended.",
        recommendation: :improve_and_proceed
      )
    end

    # Apply improvements to a spec
    # @param spec_content [String] original spec
    # @param result [CriticResult] critic result with improvements
    # @return [String] improved spec content
    def apply_improvements(spec_content, result)
      return spec_content if result.approved?
      return spec_content if result.improvements.empty? && result.missing_sections.empty?

      improved = spec_content.dup

      # Add missing sections at the end
      result.missing_sections.each do |missing|
        improved += "\n\n## #{missing.section}\n\n#{missing.suggested_content}"
      end

      # Log improvements (actual text replacement would need more sophisticated parsing)
      result.improvements.each do |imp|
        logger.detail("Suggested improvement in #{imp.section}: #{imp.reason}")
      end

      improved
    end

    # Generate feedback for spec regeneration
    # @param result [CriticResult] the critic's findings
    # @return [String] formatted feedback for the spec generator
    def generate_regeneration_feedback(result)
      return nil if result.approved?

      parts = ["SPEC CRITIC FEEDBACK - Issues to address in regeneration:\n"]

      # Add blockers first
      result.blockers.each_with_index do |issue, idx|
        parts << "#{idx + 1}. [BLOCKER] #{issue.problem}"
        parts << "   Section: #{issue.section}"
        parts << "   Impact: #{issue.impact}"
        parts << "   Fix: #{issue.suggested_fix}"
        parts << ""
      end

      # Add major issues
      result.major_issues.each_with_index do |issue, idx|
        parts << "#{result.blockers.count + idx + 1}. [MAJOR] #{issue.problem}"
        parts << "   Section: #{issue.section}"
        parts << "   Fix: #{issue.suggested_fix}"
        parts << ""
      end

      # Add missing sections
      if result.missing_sections.any?
        parts << "MISSING SECTIONS TO ADD:"
        result.missing_sections.each do |missing|
          parts << "- #{missing.section}: #{missing.description}"
        end
        parts << ""
      end

      parts << "Please regenerate the spec addressing these issues."
      parts.join("\n")
    end

    private

    def load_prompt_template
      template_path = File.join(Orchestrator.root, "lib/orchestrator/prompts/feature_spec_critic.md")
      File.read(template_path)
    end

    def build_prompt(feature_data, spec_content)
      # Extract feature info
      feature_name = feature_data["name"] || feature_data[:name] || "Unknown"
      feature_id = feature_data["id"] || feature_data[:id] || "unknown"
      feature_desc = feature_data["description"] || feature_data[:description] || "No description"
      dependencies = feature_data["depends_on"] || feature_data[:depends_on] || []

      # Build decomposition context
      decomposition_context = build_decomposition_context(feature_data)

      # Substitute template variables
      prompt = @prompt_template.dup
      prompt.gsub!("{{FEATURE_NAME}}", feature_name)
      prompt.gsub!("{{FEATURE_ID}}", feature_id)
      prompt.gsub!("{{FEATURE_DESCRIPTION}}", feature_desc)
      prompt.gsub!("{{FEATURE_DEPENDENCIES}}", dependencies.empty? ? "None" : dependencies.join(", "))
      prompt.gsub!("{{FEATURE_SPEC_CONTENT}}", spec_content)
      prompt.gsub!("{{DECOMPOSITION_CONTEXT}}", decomposition_context)

      prompt
    end

    def build_decomposition_context(feature_data)
      parts = []

      # Layers
      layers = feature_data["layers"] || feature_data[:layers] || []
      if layers.any?
        parts << "**Layers to implement**:"
        layers.each_with_index do |layer, idx|
          layer_type = layer["type"] || layer[:type]
          layer_desc = layer["description"] || layer[:description]
          parts << "  #{idx}. #{layer_type}: #{layer_desc}"
        end
      end

      # Success criteria
      criteria = feature_data["success_criteria"] || feature_data[:success_criteria] || []
      if criteria.any?
        parts << "\n**Success criteria**:"
        criteria.each { |c| parts << "  - #{c}" }
      end

      # Test steps
      test_steps = feature_data["test_steps"] || feature_data[:test_steps] || []
      if test_steps.any?
        parts << "\n**Test steps**:"
        test_steps.each do |step|
          action = step["action"] || step[:action]
          parts << "  - #{action}: #{step.reject { |k, _| k.to_s == "action" }.values.join(", ")}"
        end
      end

      # Existing dependencies
      existing_deps = feature_data["existing_dependencies"] || feature_data[:existing_dependencies] || []
      if existing_deps.any?
        parts << "\n**Existing code dependencies**:"
        existing_deps.each do |dep|
          file = dep["file"] || dep[:file]
          type = dep["type"] || dep[:type]
          parts << "  - #{file} (#{type})"
        end
      end

      parts.empty? ? "No decomposition context available" : parts.join("\n")
    end

    def parse_response(response)
      result = CriticResult.new(
        verdict: :approve,
        confidence: 0.5, # Conservative default - if parsing fails, assume medium confidence
        issues: [],
        missing_sections: [],
        improvements: [],
        summary: "",
        recommendation: :proceed
      )

      # Extract the SPEC_CRITIC_RESULT block
      # Use \z for end-of-string (not $, which matches end-of-line in multiline mode)
      if response =~ /SPEC_CRITIC_RESULT:\s*\n(.*?)(?:```|\z)/m
        result_block = ::Regexp.last_match(1)

        # Parse verdict
        if result_block =~ /verdict:\s*(\w+)/i
          verdict_str = ::Regexp.last_match(1).downcase
          result.verdict = case verdict_str
                           when "approve" then :approve
                           when "needs_improvement" then :needs_improvement
                           when "reject" then :reject
                           else :needs_improvement
                           end
        end

        # Parse confidence - handle multiple formats:
        # - "confidence: 0.85" (decimal)
        # - "confidence: 85%" (percentage)
        # - "confidence: 0.85 (85%)" (both)
        confidence_parsed = false
        if result_block =~ /confidence:\s*([\d.]+)\s*%/i
          # Percentage format: 85% -> 0.85
          result.confidence = ::Regexp.last_match(1).to_f / 100.0
          confidence_parsed = true
        elsif result_block =~ /confidence:\s*([\d.]+)/i
          val = ::Regexp.last_match(1).to_f
          # If value > 1, treat as percentage
          result.confidence = val > 1.0 ? val / 100.0 : val
          confidence_parsed = true
        end

        unless confidence_parsed
          logger.warn("Could not parse confidence from critic response, using default 0.5")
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
                                  when "improve_and_proceed" then :improve_and_proceed
                                  when "regenerate_spec" then :regenerate_spec
                                  else :improve_and_proceed
                                  end
        end

        # Parse issues
        result.issues = parse_issues(result_block)

        # Parse missing sections
        result.missing_sections = parse_missing_sections(result_block)

        # Parse improvements
        result.improvements = parse_improvements(result_block)
      else
        # No structured output
        if response.downcase.include?("reject") || response.downcase.include?("blocker")
          result.verdict = :reject
          result.recommendation = :regenerate_spec
        elsif response.downcase.include?("improve") || response.downcase.include?("issue")
          result.verdict = :needs_improvement
          result.recommendation = :improve_and_proceed
        end
        result.summary = "Unstructured critic response - manual review needed"
        result.confidence = 0.5
      end

      result
    end

    def parse_issues(result_block)
      issues = []

      return issues unless result_block =~ /issues:\s*\n/i

      issue_blocks = result_block.split(/(?=\s+-\s*id:\s*SPEC-)/i)

      issue_blocks.each do |block|
        next unless block =~ /id:\s*(SPEC-\d+)/i

        issue = Issue.new(id: ::Regexp.last_match(1))

        issue.category = parse_field(block, :category)&.downcase&.to_sym
        issue.severity = parse_field(block, :severity)&.downcase&.to_sym || :major
        issue.section = parse_field(block, :section)
        issue.problem = parse_field(block, :problem)
        issue.impact = parse_field(block, :impact)
        issue.suggested_fix = parse_field(block, :suggested_fix)

        issues << issue if issue.problem
      end

      issues
    end

    def parse_missing_sections(result_block)
      sections = []

      return sections unless result_block =~ /missing_sections:\s*\n/i

      if result_block =~ /missing_sections:\s*\n(.*?)(?=\nimprovements:|\nsummary:|\nrecommendation:|$)/m
        section_text = ::Regexp.last_match(1)

        section_blocks = section_text.split(/(?=\s+-\s*section:)/i)

        section_blocks.each do |block|
          next unless block =~ /section:\s*(.+)/i

          section = MissingSection.new(
            section: ::Regexp.last_match(1).strip,
            description: parse_field(block, :description),
            suggested_content: parse_multiline_field(block, :suggested_content)
          )

          sections << section if section.section
        end
      end

      sections
    end

    def parse_improvements(result_block)
      improvements = []

      return improvements unless result_block =~ /improvements:\s*\n/i

      if result_block =~ /improvements:\s*\n(.*?)(?=\nsummary:|\nrecommendation:|$)/m
        imp_text = ::Regexp.last_match(1)

        imp_blocks = imp_text.split(/(?=\s+-\s*section:)/i)

        imp_blocks.each do |block|
          next unless block =~ /section:\s*(.+)/i

          imp = Improvement.new(
            section: ::Regexp.last_match(1).strip,
            current: parse_field(block, :current),
            suggested: parse_field(block, :suggested),
            reason: parse_field(block, :reason)
          )

          improvements << imp if imp.section
        end
      end

      improvements
    end

    def parse_field(block, field_name)
      if block =~ /#{field_name}:\s*(.+?)(?=\n\s*\w+:|$)/im
        ::Regexp.last_match(1).strip
      end
    end

    def parse_multiline_field(block, field_name)
      if block =~ /#{field_name}:\s*\|?\s*\n((?:.*?\n?)+?)(?=\n\s*-\s*\w+:|\n\w+:|\z)/im
        ::Regexp.last_match(1).strip.gsub(/^\s{4,}/, "")
      end
    end

    def log_result(result, feature_name)
      case result.verdict
      when :approve
        logger.ok("Spec Critic: APPROVED #{feature_name} (#{(result.confidence * 100).round}% confident)")
      when :needs_improvement
        logger.warn("Spec Critic: NEEDS IMPROVEMENT for #{feature_name}")
        logger.warn("  #{result.issues.count} issues, #{result.missing_sections.count} missing sections")
      when :reject
        logger.error("Spec Critic: REJECTED #{feature_name}")
        logger.error("  #{result.blockers.count} blocking issues found")
      end

      result.blockers.each do |issue|
        logger.error("  [BLOCKER] #{issue.id}: #{issue.problem}")
      end

      result.major_issues.each do |issue|
        logger.warn("  [MAJOR] #{issue.id}: #{issue.problem}")
      end

      result.missing_sections.each do |section|
        logger.warn("  [MISSING] #{section.section}")
      end

      logger.info("  Recommendation: #{result.recommendation.to_s.upcase.tr('_', ' ')}")
      logger.detail("  Summary: #{result.summary}") if result.summary&.length&.positive?
    end
  end
end

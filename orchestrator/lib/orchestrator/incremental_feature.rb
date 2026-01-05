# frozen_string_literal: true

module Orchestrator
  # Represents a feature in incremental mode
  # Can depend on existing code (not just other new features)
  class IncrementalFeature
    attr_accessor :id, :name, :description, :layers, :dependencies,
                  :existing_dependencies, :changesets, :status

    def initialize(id:, name:, description: nil)
      @id = id
      @name = name
      @description = description
      @layers = LayerDefinition.new
      @dependencies = []           # Other new features this depends on
      @existing_dependencies = []  # Existing code this depends on
      @changesets = []             # File changesets for this feature
      @status = :pending
    end

    # Add a dependency on another new feature
    def depends_on(feature_id)
      @dependencies << feature_id unless @dependencies.include?(feature_id)
      self
    end

    # Add a dependency on existing code
    def depends_on_existing(file_path:, type:, description: nil)
      @existing_dependencies << ExistingDependency.new(
        file_path: file_path,
        type: type,
        description: description
      )
      self
    end

    # Add a layer to this feature
    def add_layer(type:, files: [], description: nil, depends_on: [], operation: :create)
      @layers.add_layer(
        type: type,
        files: files,
        description: description,
        depends_on: depends_on,
        operation: operation
      )
      self
    end

    # Add a changeset (file operation)
    def add_changeset(changeset)
      @changesets << changeset
      self
    end

    # Get all files that will be created
    def files_to_create
      @changesets.select(&:create?).map(&:file_path)
    end

    # Get all files that will be edited
    def files_to_edit
      @changesets.select(&:edit?).map(&:file_path)
    end

    # Get all files involved
    def all_files
      @changesets.map(&:file_path)
    end

    # Check if this feature is ready to execute (all dependencies met)
    def ready?(completed_features:, completed_existing: [])
      # All new feature dependencies must be complete
      return false unless @dependencies.all? { |dep| completed_features.include?(dep) }

      # All existing dependencies must be validated
      return false unless @existing_dependencies.all? { |dep| dep.validated? }

      true
    end

    # Convert to hash for serialization
    def to_h
      {
        id: @id,
        name: @name,
        description: @description,
        layers: @layers.to_h,
        dependencies: @dependencies,
        existing_dependencies: @existing_dependencies.map(&:to_h),
        changesets: @changesets.map(&:to_h),
        status: @status
      }
    end

    # Create from hash
    def self.from_h(hash)
      feature = new(
        id: hash[:id],
        name: hash[:name],
        description: hash[:description]
      )
      feature.layers = LayerDefinition.from_h(hash[:layers]) if hash[:layers]
      feature.dependencies = hash[:dependencies] || []
      feature.existing_dependencies = (hash[:existing_dependencies] || []).map { |d| ExistingDependency.from_h(d) }
      feature.changesets = (hash[:changesets] || []).map { |c| Changeset.from_h(c) }
      feature.status = (hash[:status] || :pending).to_sym
      feature
    end

    # Existing code dependency
    class ExistingDependency
      attr_accessor :file_path, :type, :description, :validated

      def initialize(file_path:, type:, description: nil)
        @file_path = file_path
        @type = type  # :model, :service, :component, etc.
        @description = description
        @validated = false
      end

      def validated?
        @validated
      end

      def validate!(workspace)
        full_path = File.join(workspace, @file_path)
        @validated = File.exist?(full_path)
      end

      def to_h
        {
          file_path: @file_path,
          type: @type,
          description: @description,
          validated: @validated
        }
      end

      def self.from_h(hash)
        dep = new(
          file_path: hash[:file_path],
          type: hash[:type]&.to_sym,
          description: hash[:description]
        )
        dep.validated = hash[:validated] || false
        dep
      end
    end
  end
end

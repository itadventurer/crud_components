# frozen_string_literal: true

module CrudComponents
  # The resolved, validated description of how a model appears in the UI.
  # Built lazily per model class and memoized; works for models without any
  # declaration (rule zero: everything is derived from what Rails knows).
  class Structure
    RENDERER_GEMS = {
      markdown: %w[commonmarker redcarpet kramdown],
      asciidoc: %w[asciidoctor]
    }.freeze

    # The fieldsets form_fieldset can pick, minus :default. Those are the ones
    # whose fields have to be renderable as a form.
    FORM_FIELDSET_NAMES = %i[form new edit create update].freeze

    class << self
      # The attributes a model declares `secret: true`, read from its
      # declaration without building the structure.
      def secret_attribute_names(model)
        builder = find_builder(model)
        return [] unless builder

        builder.declarations.select { |_, decl| decl[:options][:secret] }.keys
      end

      def for(model)
        unless model.respond_to?(:columns_hash)
          raise ArgumentError, "#{model.inspect} is not an ActiveRecord model class"
        end

        cached = model.instance_variable_get(:@_crud_structure) if model.instance_variable_defined?(:@_crud_structure)
        return cached if cached

        structure = new(model, find_builder(model))
        model.instance_variable_set(:@_crud_structure, structure)
        structure
      end

      private

      # Class-level ivars are not inherited; walk up for STI subclasses.
      def find_builder(model)
        klass = model
        while klass.respond_to?(:instance_variable_defined?)
          if klass.instance_variable_defined?(:@_crud_structure_block)
            block = klass.instance_variable_get(:@_crud_structure_block)
            return Builder.new(model, &block) if block
          end
          klass = klass.superclass
          break if klass.nil? || klass == ActiveRecord::Base
        end
        nil
      end
    end

    # identity_preloads: associations to eager-load whenever this model is shown
    # as another model's association cell (its label/render dependencies), from
    # `label …, preload:` and the standalone `preload` declaration.
    # admin_options: the `admin` declaration — a Hash of options, `false` when
    # the model opted out, nil when it said nothing.
    attr_reader :model, :identify_by, :identity_preloads, :admin_options, :app_path_block

    def initialize(model, builder = nil)
      @model = model
      @declarations = builder&.declarations || {}
      @label_decl = builder&.label_decl
      @identify_by = builder&.identify_by_decl || default_identify_by
      @icon_decl = builder&.icon_decl
      @admin_options = builder&.admin_decl
      @app_path_block = builder&.app_path_decl
      @search_decl = builder&.search_decl
      @identity_preloads = ((builder&.label_preload_decl || []) + (builder&.preload_decl || [])).uniq
      @declared_actions = builder&.actions || {}
      @declared_fieldsets = builder&.fieldsets || {}
      @fields = {}
      validate!
    end

    # A model that uses FriendlyId is addressed by its slug column unless it
    # declares `identify_by`; any other model by its id.
    def default_identify_by
      return :id unless model.respond_to?(:friendly_id_config)

      column = model.friendly_id_config.query_field.to_s
      model.column_names.include?(column) ? column.to_sym : :id
    end

    # What identifies a record in a URL, a checkbox or a filter: its
    # `identify_by` value, or its primary key when that value is blank (a slug
    # column that was never filled).
    def identify_value(record)
      record.public_send(identify_by).presence || record.public_send(model.primary_key)
    end

    # The inverse of {#identify_value}: the records of `scope` that `values`
    # name. A primary key only names a record whose `identify_by` value is
    # blank, so a numeric slug never matches another record's id.
    def identified_by(scope, values)
      named = scope.where(identify_by => values)
      return named if identify_by.to_s == model.primary_key.to_s

      named.or(scope.where(identify_by => [nil, '']).where(model.primary_key => values))
    end

    # ── fields ───────────────────────────────────────────────────────────────
    def field(name)
      @fields[name.to_sym] ||= resolve_field(name.to_sym)
    end

    # The :all set: every column (foreign keys swapped for their belongs_to),
    # then Active Storage attachments, then non-belongs_to associations
    # (has_many / habtm / has_one), then any declared computed fields — all
    # derived, in a stable order.
    def default_field_names
      @default_field_names ||= begin
        base = column_field_names + attachment_field_names + association_field_names
        base + (@declarations.keys - base)
      end
    end

    # Active Storage attachments (has_one_attached / has_many_attached),
    # surfaced as image fields — derived, no declaration needed.
    def attachment_field_names
      @attachment_field_names ||=
        model.respond_to?(:reflect_on_all_attachments) ? model.reflect_on_all_attachments.map(&:name) : []
    end

    # has_many / habtm / has_one — belongs_to already arrive via the FK swap.
    # Active Storage's generated join associations (images_attachments/_blobs)
    # and ActionText's rich-text associations are not user-facing columns.
    def association_field_names
      @association_field_names ||=
        model.reflect_on_all_associations.reject(&:belongs_to?).map(&:name)
             .reject { |n| n.to_s.start_with?('rich_text_', 'with_attached_') }
             .reject { |n| attachment_support_names.include?(n) }
    end

    # The join associations behind each attachment — excluded from the field
    # universe, since the attachment itself is the field.
    def attachment_support_names
      @attachment_support_names ||=
        attachment_field_names.flat_map do |att|
          %W[#{att}_attachment #{att}_attachments #{att}_blob #{att}_blobs].map(&:to_sym)
        end
    end

    # ── fieldsets ────────────────────────────────────────────────────────────
    # :default always exists; :index and :show fall back to :default when not
    # declared; any other name must be declared (typo protection).
    def fieldset(name = :default)
      name = (name || :default).to_sym
      return @declared_fieldsets[name] if @declared_fieldsets.key?(name)
      return default_fieldset if %i[default index show].include?(name)

      known = (@declared_fieldsets.keys + [:default]).uniq
      raise UnknownFieldsetError, "#{model} has no fieldset :#{name} — " \
                                  "available: #{known.map(&:inspect).join(', ')}"
    end

    def default_fieldset
      @default_fieldset ||= Fieldset.new(:default, :all)
    end

    # The fieldsets this model actually declared (no derived defaults).
    def declared_fieldset_names = @declared_fieldsets.keys

    def fieldset_fields(fieldset)
      names = fieldset.all_fields? ? default_field_names : fieldset.field_names
      names.map { |name| field(name) }
    end

    def secret_field_names
      @secret_field_names ||= @declarations.select { |_, decl| decl[:options][:secret] }.keys
    end

    def fieldset_filter_fields(fieldset)
      (fieldset_fields(fieldset) + fieldset.filter_names.map { |name| field(name) })
        .uniq.select(&:filterable?)
    end

    def fieldset_sortable_fields(fieldset)
      fieldset_fields(fieldset).select(&:sortable?)
    end

    # ── forms ──────────────────────────────────────────────────────────────
    # Form field selection falls back most-specific-first:
    #   the action's own fieldset → :form → :default.
    def form_fieldset(action = nil)
      names = [action, :form, :default].compact
      names.each do |name|
        return @declared_fieldsets[name] if @declared_fieldsets.key?(name)
      end
      default_fieldset
    end

    # Editable, permitted fields of the form fieldset, as a strong-params
    # permit list (symbols and nested hashes) — the controller's single
    # source of truth, so form and params can never drift.
    def permitted_params(action, context, record = nil)
      fields = fieldset_fields(form_fieldset(action)).select(&:form_control)
      fields.each { |field| require_record_for!(field) } if record.nil?
      fields.select do |field|
        field.permitted?(context, record) && field.editable? && field.editable_permitted?(context, record)
      end.flat_map(&:permit_params)
    end

    # A condition that decides per record cannot be decided without one. Guessing
    # either way is worse than saying so: permitting writes the form never offers,
    # denying makes a field that looks saveable silently not save.
    def require_record_for!(field)
      condition = %i[if editable].find { |key| Permission.record_dependent?(field.options[key]) }
      return unless condition

      raise DefinitionError,
            "#{model}.#{field.name}: #{condition}: decides per record, so the permit list needs the record " \
            "it is about — CrudComponents.permitted_attributes(#{model}, action: …, ability: …, record: @record)"
    end

    # ── identity ─────────────────────────────────────────────────────────────
    def label_source
      return @label_decl if @label_decl

      @label_source ||= %i[name title].find { |attr| model.columns_hash.key?(attr.to_s) } ||
                        model.columns.find { |col| col.type == :string && secret_field_names.exclude?(col.name.to_sym) }
                             &.name&.to_sym
    end

    def label_for(record, context = nil)
      case (source = label_source)
      when Proc then context ? context.instance_exec(record, &source) : source.call(record)
      when Symbol then record.public_send(source)
      else "#{model.model_name.human} ##{record.id}"
      end
    end

    # The field whose cell carries the record link (nil for block labels).
    def label_field_name
      label_source.is_a?(Symbol) ? label_source : nil
    end

    # The label as a real database column, else nil (block label, or a Symbol
    # naming a computed method). Only a column can be sorted or LIKE-matched.
    def label_column_name
      name = label_field_name
      name if name && model.column_names.include?(name.to_s)
    end

    # The icon name (no library prefix) badging this model: the declared `icon`,
    # else the name-based guess in `config.model_icons` (keyed by the singular
    # underscored model name), else `config.model_fallback_icon` (nil = none).
    # Resolved per call so a host's config changes apply without rebuilding.
    def icon
      @icon_decl || CrudComponents.config.model_icons[model.model_name.element] ||
        CrudComponents.config.model_fallback_icon
    end

    # ── search ───────────────────────────────────────────────────────────────
    # nil when search_in is a custom block (delegation is then impossible).
    def search_in_spec
      return nil if @search_decl.is_a?(Proc)

      @search_in_spec ||= @search_decl.presence || default_search_spec
    end

    # "Search what you see": with no search_in declared, ?q= covers the text
    # shown on the index — own string/text columns, plus associations through
    # their label. Columns you never display, and secrets, are never reached.
    # Derived from the index fieldset; declared search_in wins.
    def default_search_spec
      fieldset_fields(fieldset(:index)).filter_map(&:search_spec_entry).uniq
    end

    def searchable?
      @search_decl.is_a?(Proc) || search_in_spec.any?
    end

    def apply_search(scope, query_string, permission: nil)
      if @search_decl.is_a?(Proc)
        @search_decl.call(scope.extending(WhereLike), query_string)
      else
        spec = permission ? permitted_search_spec(permission) : search_in_spec
        spec.any? ? LikeSpec.apply(scope, spec, query_string) : scope
      end
    end

    # A declared, permission-gated column (`attribute :x, if: :manage`) is
    # hidden everywhere including ?q= — so drop it from the search spec for a
    # user who may not see it. Undeclared columns in the default spec are
    # model-global search by design and stay.
    def permitted_search_spec(permission)
      search_in_spec.reject do |entry|
        entry.is_a?(Symbol) && model.columns_hash.key?(entry.to_s) &&
          @declarations.key?(entry) && !field(entry).permitted?(permission)
      end
    end

    # ── actions ──────────────────────────────────────────────────────────────
    def actions
      @actions ||= begin
        derived = %i[new show edit destroy].index_with { |name| Action.new(name, derived: true) }
        merged = derived.merge(@declared_actions)
        custom = @declared_actions.keys - derived.keys
        order = [:new, :show, :edit, *custom, :destroy]
        order.index_with { |name| merged.fetch(name) }
      end
    end

    def action(name)
      actions[name.to_sym] || raise(DefinitionError, "#{model} has no action :#{name} — " \
                                                     "available: #{actions.keys.map(&:inspect).join(', ')}")
    end

    # A fieldset's actions: list is authoritative per kind: listing only row
    # actions curates the row buttons without losing the derived :new button
    # (and vice versa). An empty list hides everything.
    def fieldset_actions(fieldset, on:)
      of_kind = ->(a) { a.public_send("#{on}?") }
      names = fieldset.action_names
      return actions.values.select(&of_kind) if names.nil?
      return [] if names.empty?

      listed = names.map { |name| action(name) }.select(&of_kind)
      listed.any? ? listed : actions.values.select(&of_kind)
    end

    # ── validation (DefinitionError with a way out, at first build) ──────────
    private

    def validate!
      @declarations.each_key { |name| field(name) }
      validate_renderer_gems!
      validate_nested!
      validate_choices!
      validate_scope_by_ability!
      validate_secrets!
      validate_fieldsets!
    end

    # `choices:` narrows an association's select; anywhere else it would be inert.
    def validate_choices!
      @declarations.each do |name, decl|
        choices = decl[:options][:choices]
        next if choices.nil?

        unless field(name).is_a?(Fields::AssociationChoices)
          raise DefinitionError, "#{model}.#{name}: choices: needs a belongs_to, has_one, has_many or habtm " \
                                 'association; a typed filter takes filter_choices:'
        end
        next if choices.respond_to?(:call)

        raise DefinitionError, "#{model}.#{name}: choices: takes a callable receiving the target relation, " \
                               "e.g. ->(scope) { scope.where(active: true) } — got #{choices.inspect}"
      end
    end

    # `scope_by_ability:` narrows a has_many / habtm cell; anywhere else it would be inert.
    def validate_scope_by_ability!
      @declarations.each do |name, decl|
        next unless decl[:options].key?(:scope_by_ability)

        value = decl[:options][:scope_by_ability]
        unless field(name).is_a?(Fields::HasManyField)
          raise DefinitionError, "#{model}.#{name}: scope_by_ability: needs a has_many or habtm association"
        end
        next if value.is_a?(TrueClass) || value.is_a?(FalseClass)

        raise DefinitionError, "#{model}.#{name}: scope_by_ability: takes true or false, got #{value.inspect}"
      end
    end

    def validate_renderer_gems!
      @declarations.each do |name, decl|
        gems = RENDERER_GEMS[decl[:options][:as]]
        next unless gems
        next if gems.any? { |gem_name| try_require(gem_name) }

        raise DefinitionError, "#{model}.#{name}: as: :#{decl[:options][:as]} needs one of these gems " \
                               "in your bundle: #{gems.join(', ')}"
      end
    end

    def try_require(gem_name)
      require gem_name
      true
    rescue LoadError
      false
    end

    # `nested:` without accepts_nested_attributes_for renders inputs whose params
    # the model throws away — silently, which is the worst kind of wrong.
    def validate_nested!
      @declarations.each do |name, decl|
        next if decl[:options][:nested].nil?

        reflection = model.reflect_on_association(name)
        raise DefinitionError, "#{model}.#{name}: nested: needs an association" if reflection.nil?

        if reflection.polymorphic?
          raise DefinitionError, "#{model}.#{name}: nested: needs one target model; " \
                                 'a polymorphic belongs_to keeps its picker'
        end

        options = model.nested_attributes_options[name]
        if options.nil?
          raise DefinitionError, "#{model}.#{name}: nested: needs " \
                                 "accepts_nested_attributes_for :#{name} on the model, or the " \
                                 'submitted attributes are thrown away'
        end

        next unless reflection.collection? && !options[:allow_destroy]

        raise DefinitionError, "#{model}.#{name}: nested: on a collection needs " \
                               "accepts_nested_attributes_for :#{name}, allow_destroy: true — " \
                               'rows could be added but never removed'
      end
    end

    SECRET_COLUMN_TYPES = %i[string text].freeze
    private_constant :SECRET_COLUMN_TYPES

    # A secret needs a column that holds text, and nothing may reach its value:
    # no `filter:`/`sort:` block (presence is built in) and no `search_in`.
    def validate_secrets!
      @declarations.each do |name, decl|
        secret = decl[:options][:secret]
        next if secret.nil? || secret == false
        unless secret == true
          raise DefinitionError, "#{model}.#{name}: secret: takes true or false, got #{secret.inspect}"
        end

        validate_secret_column!(name)
        validate_secret_facets!(name, decl[:facets] || {})
      end
      searched = (@search_decl.is_a?(Array) ? @search_decl.grep(Symbol) : []) & secret_field_names
      return if searched.empty?

      raise DefinitionError, "#{model}: search_in cannot search the secret #{searched.first}"
    end

    def validate_secret_column!(name)
      column = model.columns_hash[name.to_s]
      return if column && SECRET_COLUMN_TYPES.include?(column.type)

      raise DefinitionError, "#{model}.#{name}: secret: needs a string or text column to write to"
    end

    def validate_secret_facets!(name, facets)
      facet = %i[filter sort].find { |key| facets.key?(key) && facets[key] != false }
      return unless facet

      raise DefinitionError, "#{model}.#{name}: a secret filters and sorts by presence only; " \
                             "#{facet} takes only false"
    end

    def validate_fieldsets!
      @declared_fieldsets.each_value do |fs|
        fs.field_names.each { |name| field(name) } unless fs.all_fields?
        fs.filter_names.each do |name|
          next if field(name).filterable?

          raise DefinitionError, "#{model}: fieldset :#{fs.name} lists :#{name} under filters:, " \
                                 'but that field is not filterable — give it a filter facet first'
        end
        validate_form_fieldset!(fs)
        fs.action_names&.each { |name| action(name) }
      end
    end

    # A field without a form control cannot appear in a form at all — not as an
    # input, not read-only, because Presenters::Form drops it. Listing one in a
    # form fieldset used to do nothing whatsoever, which reads like a rendering
    # bug from the outside. :default is left alone: it is the catch-all every
    # model has, and it legitimately holds computed fields for the other views.
    def validate_form_fieldset!(fieldset)
      return unless FORM_FIELDSET_NAMES.include?(fieldset.name)
      return if fieldset.all_fields?

      fieldset.field_names.each do |name|
        next if field(name).form_control

        raise DefinitionError, "#{model}: fieldset :#{fieldset.name} lists :#{name}, but that field " \
                               'has no form control, so it can never appear in the form. Give it one ' \
                               "with form_as: (attribute :#{name}, form_as: :string), back it with a " \
                               'column, association, enum or attachment, or drop it from the fieldset.'
      end
    end

    def resolve_field(name)
      decl = @declarations[name] || {}
      return Fields::SecretField.new(name, model, decl[:options], decl[:facets] || {}) if decl.dig(:options, :secret)

      field_class_for(name, decl[:facets] || {})
        .new(name, model, decl[:options] || {}, decl[:facets] || {})
    end

    def field_class_for(name, facets)
      if name.to_s.include?('.')
        Fields::PathField
      elsif model.defined_enums.key?(name.to_s)
        Fields::EnumField
      elsif (reflection = model.reflect_on_association(name))
        association_field_class(name, reflection)
      elsif model.respond_to?(:reflect_on_attachment) && model.reflect_on_attachment(name)
        Fields::AttachmentField
      elsif (column = model.columns_hash[name.to_s])
        column_field_class(column)
      elsif facets[:render] || model.method_defined?(name)
        Fields::ComputedField
      else
        raise DefinitionError, "#{model} has no column, enum, association or public method '#{name}'. " \
                               "Computed fields need a render facet: attribute(:#{name}) { |record| ... }"
      end
    end

    def association_field_class(name, reflection)
      if nested?(name)
        reflection.collection? ? Fields::NestedCollectionField : Fields::NestedField
      else
        reflection.collection? ? Fields::HasManyField : Fields::BelongsToField
      end
    end

    def nested?(name)
      !@declarations.dig(name, :options, :nested).nil?
    end

    def column_field_class(column)
      case column.type
      when :text then Fields::TextField
      when :integer, :float, :decimal then Fields::NumericField
      when :date, :datetime, :timestamp, :timestamptz then Fields::DateField
      when :boolean then Fields::BooleanField
      when :json, :jsonb then Fields::JsonField
      else Fields::StringField
      end
    end

    def column_field_names
      @column_field_names ||= begin
        by_foreign_key = {}
        polymorphic_type_columns = []
        model.reflect_on_all_associations(:belongs_to).each do |ref|
          by_foreign_key[ref.foreign_key.to_s] = ref.name
          polymorphic_type_columns << ref.foreign_type.to_s if ref.polymorphic?
        end

        model.columns.filter_map do |col|
          next nil if polymorphic_type_columns.include?(col.name)

          by_foreign_key[col.name] || col.name.to_sym
        end.uniq
      end
    end
  end
end

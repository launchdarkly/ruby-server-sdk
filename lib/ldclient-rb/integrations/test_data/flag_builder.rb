require 'ldclient-rb/util'
require 'ldclient-rb/context'
require 'set'

module LaunchDarkly
  module Integrations
    class TestData
      # Constants for boolean flag variation indices
      TRUE_VARIATION_INDEX = 0
      FALSE_VARIATION_INDEX = 1

      # @api private
      def self.variation_for_boolean(variation)
        variation ? TRUE_VARIATION_INDEX : FALSE_VARIATION_INDEX
      end

      #
      # A builder for feature flag configurations to be used with {TestData}.
      #
      # @see TestData#flag
      # @see TestData#update
      #
      class FlagBuilder
        # @return [String] the flag key
        attr_reader :key

        # @api private
        def initialize(key)
          @key = key.to_s
          @_on = true
          @_variations = []
          @_off_variation = nil
          @_fallthrough_variation = nil
          @_targets = {}
          @_rules = []
          @_migration_settings = nil
          @_sampling_ratio = nil
          @_exclude_from_summaries = false
        end

        # Creates a deep copy of the flag builder when the object is duplicated or cloned.
        # Subsequent updates to the original `FlagBuilder` object will not update the
        # copy and vice versa.
        #
        # This method is automatically invoked by Ruby's `dup` and `clone` methods.
        # Immutable instance variables (strings, numbers, booleans, nil) are automatically
        # copied by the `super` call. Only mutable collections need explicit deep copying.
        #
        # @api private
        def initialize_copy(other)
          super(other)
          @_variations = @_variations.clone
          @_targets = deep_copy_targets
          @_rules = deep_copy_rules
        end

        #
        # Sets targeting to be on or off for this flag.
        #
        # The effect of this depends on the rest of the flag configuration, just as it does on the
        # real LaunchDarkly dashboard. In the default configuration that you get from calling
        # {TestData#flag} with a new flag key, the flag will return `false`
        # whenever targeting is off, and `true` when targeting is on.
        #
        # @param on [Boolean] true if targeting should be on
        # @return [FlagBuilder] the flag builder
        #
        def on(on)
          @_on = on
          self
        end

        #
        # Specifies the fallthrough variation. The fallthrough is the value
        # that is returned if targeting is on and the context was not matched by a more specific
        # target or rule.
        #
        # If the flag was previously configured with other variations and the variation specified is a boolean,
        # this also changes it to a boolean flag.
        #
        # @param variation [Boolean, Integer] true or false or the desired fallthrough variation index:
        #                  0 for the first, 1 for the second, etc.
        # @return [FlagBuilder] the flag builder
        #
        def fallthrough_variation(variation)
          if LaunchDarkly::Impl::Util.bool?(variation)
            boolean_flag.fallthrough_variation(TestData.variation_for_boolean(variation))
          else
            @_fallthrough_variation = variation
            self
          end
        end

        #
        # Specifies the off variation. This is the variation that is returned
        # whenever targeting is off.
        #
        # If the flag was previously configured with other variations and the variation specified is a boolean,
        # this also changes it to a boolean flag.
        #
        # @param variation [Boolean, Integer] true or false or the desired off variation index:
        #                  0 for the first, 1 for the second, etc.
        # @return [FlagBuilder] the flag builder
        #
        def off_variation(variation)
          if LaunchDarkly::Impl::Util.bool?(variation)
            boolean_flag.off_variation(TestData.variation_for_boolean(variation))
          else
            @_off_variation = variation
            self
          end
        end

        #
        # Sets the migration settings for this flag.
        #
        # @param settings [Hash, nil] the settings from {FlagMigrationSettingsBuilder#build}
        # @return [FlagBuilder] the flag builder
        #
        def migration_settings(settings)
          @_migration_settings = settings
          self
        end

        #
        # Sets the sampling ratio for this flag. The ratio controls the emission rate of feature, debug and
        # migration op events.
        #
        # General usage does not require this method.
        #
        # @param ratio [Integer]
        # @return [FlagBuilder] the flag builder
        #
        def sampling_ratio(ratio)
          @_sampling_ratio = ratio
          self
        end

        #
        # Sets whether to exclude this flag from summary events. Use this to limit the size of summary events
        # when flag payloads are large.
        #
        # General usage does not require this method.
        #
        # @param exclude [Boolean]
        # @return [FlagBuilder] the flag builder
        #
        def exclude_from_summaries(exclude)
          @_exclude_from_summaries = exclude
          self
        end

        #
        # A shortcut for setting the flag to use the standard boolean configuration.
        #
        # This is the default for all new flags created with {TestData#flag}.
        #
        # The flag will have two variations, `true` and `false` (in that order);
        # it will return `false` whenever targeting is off, and `true` when targeting is on
        # if no other settings specify otherwise.
        #
        # @return [FlagBuilder] the flag builder
        #
        def boolean_flag
          return self if boolean_flag?

          variations(true, false).fallthrough_variation(TRUE_VARIATION_INDEX).off_variation(FALSE_VARIATION_INDEX)
        end

        #
        # Changes the allowable variation values for the flag.
        #
        # The value may be of any valid JSON type. For instance, a boolean flag
        # normally has `true, false`; a string-valued flag might have
        # `'red', 'green'`; etc.
        #
        # The flag data keeps references to array and hash values. It does not copy them. Do not
        # modify a value after you pass it to this method. A change to it also changes the flag data,
        # so evaluations return the changed value.
        #
        # @example A single variation
        #    td.flag('new-flag').variations(true)
        #
        # @example Multiple variations
        #   td.flag('new-flag').variations('red', 'green', 'blue')
        #
        # @param variations [Array<Object>] the desired variations
        # @return [FlagBuilder] the flag builder
        #
        def variations(*variations)
          @_variations = variations
          self
        end

        #
        # Sets the flag to always return the specified variation for all contexts.
        #
        # The variation is specified, targeting is switched on, and any existing targets or rules are removed.
        # The fallthrough variation is set to the specified value. The off variation is left unchanged.
        #
        # If the flag was previously configured with other variations and the variation specified is a boolean,
        # this also changes it to a boolean flag.
        #
        # @param variation [Boolean, Integer] true or false or the desired variation index to return:
        #                  0 for the first, 1 for the second, etc.
        # @return [FlagBuilder] the flag builder
        #
        def variation_for_all(variation)
          if LaunchDarkly::Impl::Util.bool?(variation)
            return boolean_flag.variation_for_all(TestData.variation_for_boolean(variation))
          end

          clear_rules.clear_targets.on(true).fallthrough_variation(variation)
        end

        #
        # Sets the flag to always return the specified variation value for all contexts.
        #
        # The value may be of any valid JSON type. This method changes the flag to have only
        # a single variation, which is this value, and to return the same variation
        # regardless of whether targeting is on or off. Any existing targets or rules
        # are removed.
        #
        # The flag data keeps references to array and hash values. It does not copy them. Do not
        # modify a value after you pass it to this method. A change to it also changes the flag data,
        # so evaluations return the changed value.
        #
        # @param value [Object] the desired value to be returned for all contexts
        # @return [FlagBuilder] the flag builder
        #
        def value_for_all(value)
          variations(value).variation_for_all(0).off_variation(0)
        end

        #
        # Sets the flag to return the specified variation for a specific user key when targeting
        # is on.
        #
        # This is a shortcut for calling {#variation_for_key} with
        # `LaunchDarkly::LDContext::KIND_DEFAULT` as the context kind.
        #
        # This has no effect when targeting is turned off for the flag.
        #
        # If the flag was previously configured with other variations and the variation specified is a boolean,
        # this also changes it to a boolean flag.
        #
        # @param user_key [String] a user key
        # @param variation [Boolean, Integer] true or false or the desired variation index to return:
        #                  0 for the first, 1 for the second, etc.
        # @return [FlagBuilder] the flag builder
        #
        def variation_for_user(user_key, variation)
          variation_for_key(LaunchDarkly::LDContext::KIND_DEFAULT, user_key, variation)
        end

        #
        # Sets the flag to return the specified variation for a specific context, identified
        # by context kind and key, when targeting is on.
        #
        # This has no effect when targeting is turned off for the flag.
        #
        # If the flag was previously configured with other variations and the variation specified is a boolean,
        # this also changes it to a boolean flag.
        #
        # @param context_kind [String] the context kind
        # @param context_key [String] the context key
        # @param variation [Boolean, Integer] true or false or the desired variation index to return:
        #                  0 for the first, 1 for the second, etc.
        # @return [FlagBuilder] the flag builder
        #
        def variation_for_key(context_kind, context_key, variation)
          if LaunchDarkly::Impl::Util.bool?(variation)
            return boolean_flag.variation_for_key(context_kind, context_key, TestData.variation_for_boolean(variation))
          end

          targets = @_targets[context_kind]
          if targets.nil?
            targets = {}
            @_targets[context_kind] = targets
          end

          @_variations.each_index do |idx|
            if idx == variation
              (targets[idx] ||= Set.new).add(context_key)
            elsif targets.key?(idx)
              targets[idx].delete(context_key)
            end
          end

          self
        end

        #
        # Starts defining a flag rule, using the "is one of" operator.
        #
        # This is a shortcut for calling {#if_match_context} with
        # `LaunchDarkly::LDContext::KIND_DEFAULT` as the context kind.
        #
        # @example create a rule that returns `true` if the name is "Patsy" or "Edina"
        #     td.flag("flag")
        #         .if_match('name', 'Patsy', 'Edina')
        #         .then_return(true)
        #
        # @param attribute [String] the user attribute to match against
        # @param values [Array<Object>] values to compare to
        # @return [FlagRuleBuilder] the flag rule builder
        #
        def if_match(attribute, *values)
          if_match_context(LaunchDarkly::LDContext::KIND_DEFAULT, attribute, *values)
        end

        #
        # Starts defining a flag rule, using the "is one of" operator. This matching expression only
        # applies to contexts of a specific kind.
        #
        # @example create a rule that returns `true` if the name attribute for the
        #     "company" context is "Ella" or "Monsoon":
        #     td.flag("flag")
        #         .if_match_context('company', 'name', 'Ella', 'Monsoon')
        #         .then_return(True)
        #
        # @param context_kind [String] the context kind
        # @param attribute [String] the context attribute to match against
        # @param values [Array<Object>] values to compare to
        # @return [FlagRuleBuilder] the flag rule builder
        #
        def if_match_context(context_kind, attribute, *values)
          flag_rule_builder = FlagRuleBuilder.new(self)
          flag_rule_builder.and_match_context(context_kind, attribute, *values)
        end

        #
        # Starts defining a flag rule, using the "is not one of" operator.
        #
        # This is a shortcut for calling {#if_not_match_context} with
        # `LaunchDarkly::LDContext::KIND_DEFAULT` as the context kind.
        #
        # @example create a rule that returns `true` if the name is neither "Saffron" nor "Bubble"
        #     td.flag("flag")
        #         .if_not_match('name', 'Saffron', 'Bubble')
        #         .then_return(true)
        #
        # @param attribute [String] the user attribute to match against
        # @param values [Array<Object>] values to compare to
        # @return [FlagRuleBuilder] the flag rule builder
        #
        def if_not_match(attribute, *values)
          if_not_match_context(LaunchDarkly::LDContext::KIND_DEFAULT, attribute, *values)
        end

        #
        # Starts defining a flag rule, using the "is not one of" operator. This matching expression only
        # applies to contexts of a specific kind.
        #
        # @example create a rule that returns `true` if the name attribute for the
        #     "company" context is neither "Pendant" nor "Sterling Cooper":
        #     td.flag("flag")
        #         .if_not_match_context('company', 'name', 'Pendant', 'Sterling Cooper')
        #         .then_return(true)
        #
        # @param context_kind [String] the context kind
        # @param attribute [String] the context attribute to match against
        # @param values [Array<Object>] values to compare to
        # @return [FlagRuleBuilder] the flag rule builder
        #
        def if_not_match_context(context_kind, attribute, *values)
          flag_rule_builder = FlagRuleBuilder.new(self)
          flag_rule_builder.and_not_match_context(context_kind, attribute, *values)
        end

        #
        # Removes any existing rules from the flag.
        # This undoes the effect of methods like {#if_match}.
        #
        # @return [FlagBuilder] the same flag builder
        #
        def clear_rules
          @_rules = []
          self
        end

        #
        # Removes any existing targets from the flag.
        # This undoes the effect of methods like {#variation_for_user}.
        #
        # @return [FlagBuilder] the same flag builder
        #
        def clear_targets
          @_targets = {}
          self
        end

        # Note that build is private by convention, because we don't want developers to
        # consider it part of the public API, but it is still called from TestData.
        #
        # Creates a dictionary representation of the flag
        #
        # @api private
        # @param version [Integer] the version number of the flag
        # @return [Hash] the dictionary representation of the flag
        #
        def build(version)
          base_flag_object = {
            key: @key,
            version: version,
            on: @_on,
            variations: @_variations,
            prerequisites: [],
            salt: '',
          }

          base_flag_object[:offVariation] = @_off_variation unless @_off_variation.nil?
          base_flag_object[:fallthrough] = { variation: @_fallthrough_variation } unless @_fallthrough_variation.nil?
          base_flag_object[:migration] = @_migration_settings unless @_migration_settings.nil?
          base_flag_object[:samplingRatio] = @_sampling_ratio unless @_sampling_ratio.nil? || @_sampling_ratio == 1
          base_flag_object[:excludeFromSummaries] = true if @_exclude_from_summaries

          targets = []
          context_targets = []
          @_targets.each do |target_context_kind, target_variations|
            target_variations.each do |var_index, target_keys|
              if target_context_kind == LaunchDarkly::LDContext::KIND_DEFAULT
                targets << { variation: var_index, values: target_keys.to_a.sort } # sorting just for test determinacy
                context_targets << { contextKind: target_context_kind, variation: var_index, values: [] }
              else
                context_targets << { contextKind: target_context_kind, variation: var_index, values: target_keys.to_a.sort } # sorting just for test determinacy
              end
            end
          end
          base_flag_object[:targets] = targets unless targets.empty?
          base_flag_object[:contextTargets] = context_targets unless context_targets.empty?

          rules = []
          @_rules.each_with_index do |rule, idx|
            rules << rule.build(idx.to_s)
          end
          base_flag_object[:rules] = rules unless rules.empty?

          base_flag_object
        end

      # @api private
        def add_rule(flag_rule_builder)
          @_rules << flag_rule_builder
        end

        private def boolean_flag?
          @_variations.length == 2 &&
            @_variations[TRUE_VARIATION_INDEX] == true &&
            @_variations[FALSE_VARIATION_INDEX] == false
        end

        private def deep_copy_targets
          to = {}
          @_targets.each do |k, v|
            to[k] = {}
            v.each do |var_idx, keys|
              to[k][var_idx] = keys.clone
            end
          end
          to
        end

        private def deep_copy_rules
          @_rules.map(&:clone)
        end

        #
        # A builder for the migration settings of a flag, for use with {FlagBuilder#migration_settings}.
        #
        # A migration flag has settings that a standard feature flag does not have. These settings control
        # things such as the rate at which the SDK checks reads for consistency between origins.
        #
        class FlagMigrationSettingsBuilder
          def initialize
            @check_ratio = nil
          end

          #
          # @param ratio [Integer]
          # @return [FlagMigrationSettingsBuilder]
          #
          def check_ratio(ratio)
            return unless ratio.is_a? Integer
            @check_ratio = ratio
            self
          end

          #
          # @return [Hash, nil] the settings, or nil if they are the defaults
          #
          def build
            return nil if @check_ratio.nil? || @check_ratio == 1

            {
              "checkRatio": @check_ratio,
            }
          end
        end
      end

      #
      # A builder for feature flag rules to be used with {FlagBuilder}.
      #
      # In the LaunchDarkly model, a flag can have any number of rules, and a rule can have any number of
      # clauses. A clause is an individual test such as "name is 'X'". A rule matches a context if all of the
      # rule's clauses match the context.
      #
      # To start defining a rule, use one of the flag builder's matching methods such as
      # {FlagBuilder#if_match}. This defines the first clause for the rule.
      # Optionally, you may add more clauses with the rule builder's methods such as
      # {#and_match} or {#and_not_match}.
      # Finally, call {#then_return} to finish defining the rule.
      #
      class FlagRuleBuilder
        # @api private
        #
        # @param flag_builder [FlagBuilder] the flag builder instance
        #
        def initialize(flag_builder)
          @_flag_builder = flag_builder
          @_clauses = []
          @_variation = nil
        end

        # @api private
        def initialize_copy(other)
          super(other)
          @_clauses = @_clauses.map(&:clone)
        end

        #
        # Adds another clause, using the "is one of" operator.
        #
        # This is a shortcut for calling {#and_match_context} with
        # `LaunchDarkly::LDContext::KIND_DEFAULT` as the context kind.
        #
        # @example create a rule that returns `true` if the name is "Patsy" and the country is "gb"
        #     td.flag('flag')
        #         .if_match('name', 'Patsy')
        #         .and_match('country', 'gb')
        #         .then_return(true)
        #
        # @param attribute [String] the user attribute to match against
        # @param values [Array<Object>] values to compare to
        # @return [FlagRuleBuilder] the flag rule builder
        #
        def and_match(attribute, *values)
          and_match_context(LaunchDarkly::LDContext::KIND_DEFAULT, attribute, *values)
        end

        #
        # Adds another clause, using the "is one of" operator. This matching expression only
        # applies to contexts of a specific kind.
        #
        # @example create a rule that returns `true` if the name attribute for the
        #     "company" context is "Ella", and the country attribute for the "company" context is "gb":
        #     td.flag('flag')
        #         .if_match_context('company', 'name', 'Ella')
        #         .and_match_context('company', 'country', 'gb')
        #         .then_return(true)
        #
        # @param context_kind [String] the context kind
        # @param attribute [String] the context attribute to match against
        # @param values [Array<Object>] values to compare to
        # @return [FlagRuleBuilder] the flag rule builder
        #
        def and_match_context(context_kind, attribute, *values)
          @_clauses << {
            contextKind: context_kind,
            attribute: attribute,
            op: 'in',
            values: values.to_a,
            negate: false,
          }
          self
        end

        #
        # Adds another clause, using the "is not one of" operator.
        #
        # This is a shortcut for calling {#and_not_match_context} with
        # `LaunchDarkly::LDContext::KIND_DEFAULT` as the context kind.
        #
        # @example create a rule that returns `true` if the name is "Patsy" and the country is not "gb"
        #     td.flag('flag')
        #         .if_match('name', 'Patsy')
        #         .and_not_match('country', 'gb')
        #         .then_return(true)
        #
        # @param attribute [String] the user attribute to match against
        # @param values [Array<Object>] values to compare to
        # @return [FlagRuleBuilder] the flag rule builder
        #
        def and_not_match(attribute, *values)
          and_not_match_context(LaunchDarkly::LDContext::KIND_DEFAULT, attribute, *values)
        end

        #
        # Adds another clause, using the "is not one of" operator. This matching expression only
        # applies to contexts of a specific kind.
        #
        # @example create a rule that returns `true` if the name attribute for the
        #     "company" context is "Ella", and the country attribute for the "company" context is not "gb":
        #     td.flag('flag')
        #         .if_match_context('company', 'name', 'Ella')
        #         .and_not_match_context('company', 'country', 'gb')
        #         .then_return(true)
        #
        # @param context_kind [String] the context kind
        # @param attribute [String] the context attribute to match against
        # @param values [Array<Object>] values to compare to
        # @return [FlagRuleBuilder] the flag rule builder
        #
        def and_not_match_context(context_kind, attribute, *values)
          @_clauses << {
            contextKind: context_kind,
            attribute: attribute,
            op: 'in',
            values: values.to_a,
            negate: true,
          }
          self
        end

        #
        # Finishes defining the rule, specifying the result as either a boolean
        # or a variation index.
        #
        # If the flag was previously configured with other variations and the variation specified is a boolean,
        # this also changes it to a boolean flag.
        #
        # @param variation [Boolean, Integer] true or false or the desired variation index:
        #                  0 for the first, 1 for the second, etc.
        # @return [FlagBuilder] the flag builder with this rule added
        #
        def then_return(variation)
          if LaunchDarkly::Impl::Util.bool?(variation)
            @_flag_builder.boolean_flag
            return then_return(TestData.variation_for_boolean(variation))
          end

          @_variation = variation
          @_flag_builder.add_rule(self)
          @_flag_builder
        end

        # Note that build is private by convention, because we don't want developers to
        # consider it part of the public API, but it is still called from FlagBuilder.
        #
        # Creates a dictionary representation of the rule
        #
        # @api private
        # @param id [String] the rule id
        # @return [Hash] the dictionary representation of the rule
        #
        def build(id)
          {
            id: 'rule' + id,
            variation: @_variation,
            clauses: @_clauses.map { |clause| clause.merge(values: clause[:values].dup) },
          }
        end
      end
    end
  end
end


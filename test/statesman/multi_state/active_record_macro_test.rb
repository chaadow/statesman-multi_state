# frozen_string_literal: true

require 'test_helper'

module Statesman
  module MultiState
    class ActiveRecordMacroTest < ActiveSupport::TestCase
      setup do
        @klass = build_ar_klass
        setup_state_machines_for(klass: @klass)
      end

      test '.has_one_state_machine define a has_many association for the transition class for each state machine' do
        statuses.each do |status|
          assert_equal ActiveRecord::Reflection::HasManyReflection,
                       @klass.reflect_on_association(:"#{status}_order_transitions").class
        end
      end

      test '.has_one_state_machine defines a default virtual attribute for each state machine when not provided' do
        assert @klass.new.respond_to?(:user_status_state_form)
      end

      test '.has_one_state_machine overrides virtual attribute name' do
        assert @klass.new.respond_to?(:my_attribute)
      end

      test '.has_one_state_machine defines active record scopes for each state machine' do
        statuses.each do |status|
          assert @klass.respond_to?(:"#{status}_in_state")
        end
      end

      test '.has_one_state_machine delegate statesman methods to the state machine klass for each state machine' do
        statuses.each do |status|
          delegated_methods.each do |meth|
            assert @klass.new.respond_to?(:"#{status}_#{meth}")
          end
        end
      end

      test '.has_one_state_machine defines i18n instance methods for each state machine' do
        order = Order.new

        # Check test/dummy/config/en.yml for translations
        statuses.each do |status|
          # order.user_status_current_state_human
          assert_equal I18n.t(order.public_send("#{status}_current_state"), scope: "statesman.#{status}_order"),
                       order.public_send("#{status}_current_state_human")

          # Ex. Order.user_status_human_wrapper
          assert_equal(
            state_machine_klass_for(klass: Order, state_machine: status)
            .public_send(:states).map { |s| [I18n.t(s, scope: "statesman.#{status}_order"), s] },
            Order.send("#{status}_human_wrapper")
          )
        end
      end

      test 'defines "#save_with_state" to handle state on creation' do
        order = Order.new
        assert_equal :user_pending, order.user_status_current_state.to_sym
        assert_equal :admin_pending, order.admin_status_current_state.to_sym
        assert_equal 0, UserStatusOrderTransition.count
        assert_equal 0, AdminStatusOrderTransition.count

        order.user_status_state_form = 'processed'
        order.admin_status_state_form = 'validated'

        order.save_with_state

        assert_equal :processed, order.user_status_current_state.to_sym
        assert_equal :validated, order.admin_status_current_state.to_sym
        # The initial transition is recorded first, then the transition to the submitted state
        assert_equal %w[user_pending processed], UserStatusOrderTransition.order(:sort_key).pluck(:to_state)
        assert_equal %w[admin_pending validated], AdminStatusOrderTransition.order(:sort_key).pluck(:to_state)
      end

      test 'save_with_state returns false and adds errors if the transition is invalid' do
        order = Order.create
        order.user_status_state_form = 'invalid_state'
        assert_equal false, order.save_with_state
        assert order.errors.any?, 'Expected errors to be present'
        assert_includes order.errors.full_messages, 'User status cannot transition from User Pending to invalid_state'
      end

      test 'save_with_state invalid transition error uses i18n and humanized state names' do
        order = Order.create
        order.user_status_state_form = 'invalid_state'
        refute order.save_with_state

        error = order.errors.find { |e| e.attribute == :user_status }
        assert_equal :invalid_transition, error.type
        assert_equal 'User Pending', error.options[:current_state]
        assert_equal 'invalid_state', error.options[:target_state]
      end

      test 'save_with_state invalid transition error humanizes the target state when defined' do
        order = Order.create
        order.user_status_state_form = 'processed'
        order.user_status_transition_to!(:processed)
        order.user_status_state_form = 'user_pending'

        refute order.save_with_state

        error = order.errors.find { |e| e.attribute == :user_status }
        assert_equal 'Processed', error.options[:current_state]
        assert_equal 'User Pending', error.options[:target_state]
      end

      test 'save_with_state does not error when setting the same state as current' do
        order = Order.create
        current_state = order.user_status_current_state

        order.user_status_state_form = current_state
        assert order.save_with_state, 'Expected save_with_state to return true'
        assert_empty order.errors, 'Expected no errors'
        assert_equal current_state, order.user_status_current_state
      end

      test 'save_with_state does not transition when a model validation fails' do
        order = Order.create!
        order.user_status_current_state # writes the initial transition
        assert_equal ['user_pending'], user_status_states(order)

        order.force_invalid = true
        order.user_status_state_form = 'processed'

        assert_equal false, order.save_with_state
        assert_includes order.errors.details[:base], { error: :invalid }
        assert_equal ['user_pending'], user_status_states(order)
        assert_equal :user_pending, Order.find(order.id).user_status_current_state.to_sym
      end

      test 'save_with_state does not transition when a model validation fails on a new record' do
        order = Order.new(force_invalid: true)
        order.user_status_state_form = 'processed'

        assert_equal false, order.save_with_state
        refute order.persisted?
        assert_equal 0, UserStatusOrderTransition.count
      end

      test 'save_with_state plays exactly one transition after a failed save is fixed' do
        order = Order.create!
        order.user_status_current_state # writes the initial transition

        order.force_invalid = true
        order.user_status_state_form = 'processed'
        refute order.save_with_state(attempt: 1)

        order.force_invalid = false
        assert order.save_with_state(attempt: 2)

        transitions = UserStatusOrderTransition.where(order:).order(:sort_key)
        assert_equal %w[user_pending processed], transitions.pluck(:to_state)
        assert_equal({ 'attempt' => 2 }, transitions.last.metadata)
        assert_equal :processed, Order.find(order.id).user_status_current_state.to_sym
      end

      test 'save_with_state drops transitions registered by other state machines when one transition is invalid' do
        order = Order.create!
        order.foreign_key_status_current_state # writes the initial transition

        # foreign_key_status is declared last, so its save_with_state runs first and
        # reaches the other machines through `super`; user_status rejects the transition.
        order.foreign_key_status_state_form = 'processed'
        order.user_status_state_form = 'not_a_state'
        refute order.save_with_state(attempt: 1)
        assert_equal ['user_pending'], ForeignKeyStatusOrderTransition.where(order:).pluck(:to_state)

        order.user_status_state_form = order.user_status_current_state
        assert order.save_with_state(attempt: 2)

        transitions = ForeignKeyStatusOrderTransition.where(order:).order(:sort_key)
        assert_equal %w[user_pending processed], transitions.pluck(:to_state)
        assert_equal({ 'attempt' => 2 }, transitions.last.metadata)
      end

      test 'reload resets state machines so current_state reflects DB changes from another instance' do
        order = Order.create!

        # Prime memoized state machine instances (they persist across `reload`)
        assert_equal :user_pending, order.user_status_current_state.to_sym
        assert_equal :admin_pending, order.admin_status_current_state.to_sym

        # Load a separate instance for the same DB row to simulate a concurrent updater
        other = Order.find(order.id)
        other.user_status_transition_to!(:processed)
        other.admin_status_transition_to!(:validated)

        # Prove the cache is stale without an explicit reset
        assert_equal :user_pending, order.user_status_current_state.to_sym
        assert_equal :admin_pending, order.admin_status_current_state.to_sym

        order.reload

        assert_equal :processed, order.user_status_current_state.to_sym
        assert_equal :validated, order.admin_status_current_state.to_sym
      end

      test 'creates initial transition for persisted record in writing role' do
        order = Order.create!
        assert_equal 0, UserStatusOrderTransition.count

        order.user_status_current_state

        assert_equal 1, UserStatusOrderTransition.count
      end

      test 'creates initial transition when the state machine was first read before persistence' do
        order = Order.new
        assert_equal :user_pending, order.user_status_current_state.to_sym

        order.save!
        order.user_status_current_state

        assert_equal ['user_pending'], UserStatusOrderTransition.where(order:).order(:sort_key).pluck(:to_state)
      end

      test 'does not create initial transition when connection is in reading role' do
        order = Order.create!
        assert_equal 0, UserStatusOrderTransition.count

        unless Order.respond_to?(:current_role) && ::ActiveRecord.respond_to?(:reading_role)
          skip 'ActiveRecord role APIs not available'
        end

        original = Order.method(:current_role)
        Order.define_singleton_method(:current_role) { ::ActiveRecord.reading_role }
        begin
          order.user_status_current_state
        ensure
          Order.define_singleton_method(:current_role, &original)
        end

        assert_equal 0, UserStatusOrderTransition.count
      end

      test 'sets an Reflection::HasOneStateMachineReflection and yield it to a block if given' do
        result = nil
        klass = build_ar_klass

        klass.has_one_state_machine :user_status, state_machine_klass: 'UserStatusOrderStateMachine',
                                                  transition_klass: 'UserStatusOrderTransition' do |reflection|
          result = reflection
        end

        assert_equal Statesman::MultiState::Reflection::HasOneStateMachineReflection, result.class
      end

      test 'adds the new states to the state_machine_reflections array' do
        klass = build_ar_klass

        assert_empty klass.state_machine_reflections

        assert_difference 'klass.state_machine_reflections.size', +2 do
          setup_state_machines_for(klass: klass)

          assert_equal statuses, klass.reflect_on_all_state_machines.map(&:name)
        end
      end

      test '.has_one_state_machine defines a public field_name reader' do
        order = Order.new
        assert Order.public_method_defined?(:user_status), 'Expected user_status to be public'
        assert_equal order.user_status_current_state, order.user_status
      end

      test '.has_one_state_machine does not clobber a pre-existing method named like field_name' do
        klass = build_ar_klass
        klass.class_eval do
          def user_status
            'pre_existing_value'
          end
        end

        klass.has_one_state_machine :user_status,
                                    state_machine_klass: 'UserStatusOrderStateMachine',
                                    transition_klass: 'UserStatusOrderTransition'

        assert_equal 'pre_existing_value', klass.new.user_status
      end

      private

      def user_status_states(order)
        UserStatusOrderTransition.where(order:).order(:sort_key).pluck(:to_state)
      end

      def statuses
        %i[user_status admin_status]
      end

      def delegated_methods
        %i[current_state in_state? transition_to transition_to! can_transition_to? history last_transition
           last_transition_to]
      end

      def setup_state_machines_for(klass:)
        klass.has_one_state_machine :user_status, state_machine_klass: 'UserStatusOrderStateMachine',
                                                  transition_klass: 'UserStatusOrderTransition'
        klass.has_one_state_machine :admin_status, state_machine_klass: 'AdminStatusOrderStateMachine',
                                                   transition_klass: 'AdminStatusOrderTransition', virtual_attribute_name: 'my_attribute'
      end

      def build_ar_klass
        Class.new(ApplicationRecord) do
          self.table_name = 'orders'
        end
      end

      def state_machine_klass_for(klass:, state_machine:)
        klass.reflect_on_state_machine(state_machine).options[:state_machine_klass].constantize
      end
    end
  end
end

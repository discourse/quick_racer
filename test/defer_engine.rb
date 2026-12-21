# frozen_string_literal: true

require "quick_racer"

QuickRacer::Context.singleton_class.send(:define_method, :defer_engine?) { true }
QuickRacer::Context.singleton_class.send(:private, :defer_engine?)

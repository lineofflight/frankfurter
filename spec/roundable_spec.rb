# frozen_string_literal: true

require_relative "helper"
require "roundable"

describe Roundable do
  include Roundable

  def formatted(value)
    return value.round if value > 5000

    pattern = if value > 80 then "%<value>.2f"
              elsif value > 20 then "%<value>.3f"
              elsif value > 1 then "%<value>.4f"
              else "%<value>.5g"
              end
    Float(format(pattern, value:))
  end

  it "matches the formatted float at thresholds, decimal ties and their neighbours" do
    values = [0.0, 5.43415e-7, 0.0999995, 0.1, 0.100005, 0.123455, 1.0, 1.00005, 1.00015, 20.0, 20.0025, 20.0035,
              80.0, 80.005, 80.015, 4999.985, 4999.995, 5000.0, 5000.5,]
    values.each do |value|
      [value.prev_float, value, value.next_float].each do |x|
        expected = formatted(x)
        actual = round(x)

        _(actual).must_be_instance_of(expected.class)
        _([actual].pack("G")).must_equal([expected].pack("G"), x.to_s)
      end
    end
  end
end

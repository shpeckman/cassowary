# spec/strength_spec.cr
require "./spec_helper"

describe Strength do
  it "orders the presets" do
    (Strength::REQUIRED > Strength::STRONG).should be_true
    (Strength::STRONG > Strength::MEDIUM).should be_true
    (Strength::MEDIUM > Strength::WEAK).should be_true
  end

  it "keeps one unit of a level above 999 units of the levels below" do
    (Strength::STRONG > Strength.new(0, 999, 999)).should be_true
    (Strength::MEDIUM > Strength.new(0, 0, 999)).should be_true
  end

  it "applies the weight and clamps each component" do
    Strength.new(0, 1, 0, 2).medium.should eq(2.0)
    Strength.new(5000, 0, 0).strong.should eq(1000.0)
    Strength.new(-1, 0, 0).strong.should eq(0.0)
  end

  it "names presets and lists custom components" do
    Strength::REQUIRED.to_s.should eq("required")
    Strength::STRONG.to_s.should eq("strong")
    Strength::WEAK.to_s.should eq("weak")
    Strength.new(0, 5, 0.5).to_s.should eq("Strength(0, 5, 0.5)")
  end

  it "reports required" do
    Strength::REQUIRED.required?.should be_true
    Strength.new(1000, 1000, 1000, 10).required?.should be_true
    Strength::STRONG.required?.should be_false
  end

  it "maps presets to strengths" do
    Strength::Preset::Medium.strength.should eq(Strength::MEDIUM)
  end

  it "rejects components and weights that aren't finite" do
    expect_raises(ArgumentError) { Strength.new(Float64::NAN, 0, 0) }
    expect_raises(ArgumentError) { Strength.new(1, 0, 0, Float64::INFINITY) }
  end
end

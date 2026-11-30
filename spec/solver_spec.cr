# spec/solver_spec.cr
require "./spec_helper"

describe Solver do
  it "solves required constraints" do
    x = Variable.new("x")
    y = Variable.new("y")
    solver = Solver.new
    solver.add(x == 20)
    solver.add(x + 2 == y + 10)
    solver.update
    x.value.should eq(20.0)
    y.value.should eq(12.0)
  end

  it "trades off non-required constraints by strength" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add((x == 10).strength(:weak))
    solver.add((x == 20).strength(:strong))
    solver.update
    x.value.should eq(20.0)
  end

  it "satisfies inequalities" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add(x >= 10)
    solver.add((x == 0).strength(:weak))
    solver.update
    x.value.should eq(10.0)
  end

  it "lays out a box with edit variables" do
    left = Variable.new("left")
    width = Variable.new("width")
    right = Variable.new("right")
    solver = Solver.new
    solver.add(right == left + width)
    solver.add(width >= 100)
    solver.add((left == 0).strength(:strong))
    solver.add_edit(width, :strong)

    solver.suggest(width, 250)
    solver.update
    left.value.should eq(0.0)
    right.value.should eq(250.0)

    solver.suggest(width, 50)
    solver.update
    width.value.should eq(100.0)
    right.value.should eq(100.0)
  end

  it "keeps a centered layout while suggesting" do
    left = Variable.new("left")
    right = Variable.new("right")
    mid = Variable.new("mid")
    solver = Solver.new
    solver.add(mid == (left + right) / 2)
    solver.add(right == left + 10)
    solver.add(right <= 100)
    solver.add(left >= 0)
    solver.add_edit(mid, :strong)

    solver.suggest(mid, 30)
    solver.update
    left.value.should eq(25.0)
    right.value.should eq(35.0)

    solver.suggest(mid, 200)
    solver.update
    right.value.should eq(100.0)
    left.value.should eq(90.0)
  end

  it "removes constraints" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add((x == 10).strength(:weak))
    strong = solver.add((x == 20).strength(:strong))
    solver.has?(strong).should be_true
    solver.remove(strong)
    solver.has?(strong).should be_false
    solver.update
    x.value.should eq(10.0)
  end

  it "removes required inequalities" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add((x == 0).strength(:weak))
    floor = solver.add(x >= 50)
    solver.update
    x.value.should eq(50.0)
    solver.remove(floor)
    solver.update
    x.value.should eq(0.0)
  end

  it "raises on duplicate and unknown constraints" do
    x = Variable.new("x")
    solver = Solver.new
    c = solver.add(x >= 0)
    expect_raises(DuplicateConstraint) { solver.add(c) }
    expect_raises(UnknownConstraint) { solver.remove(x <= 5) }
  end

  it "rejects unsatisfiable required constraints and stays usable" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add(x >= 10)
    solver.add(x <= 20)
    solver.add((x == 15).strength(:weak))
    bad = x >= 30
    expect_raises(UnsatisfiableConstraint) { solver.add(bad) }
    expect_raises(UnsatisfiableConstraint) { solver.add(x == 5) }
    solver.has?(bad).should be_false
    solver.update
    x.value.should eq(15.0)
  end

  it "rejects contradictory equalities" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add(x == 10)
    expect_raises(UnsatisfiableConstraint) { solver.add(x == 11) }
    solver.add(x == 10)
    solver.update
    x.value.should eq(10.0)
  end

  it "validates edit variables" do
    x = Variable.new("x")
    solver = Solver.new
    expect_raises(BadRequiredStrength) { solver.add_edit(x, :required) }
    solver.add_edit(x, Strength::MEDIUM)
    solver.has_edit?(x).should be_true
    expect_raises(DuplicateEdit) { solver.add_edit(x) }
    solver.remove_edit(x)
    solver.has_edit?(x).should be_false
    expect_raises(UnknownEdit) { solver.remove_edit(x) }
    expect_raises(UnknownEdit) { solver.suggest(x, 1) }
  end

  it "resets" do
    x = Variable.new("x")
    solver = Solver.new
    c = solver.add(x == 5)
    solver.add_edit(x, :weak)
    solver.reset
    solver.has?(c).should be_false
    solver.has_edit?(x).should be_false
    solver.add(x == 7)
    solver.update
    x.value.should eq(7.0)
  end

  it "solves a chain of boxes" do
    boxes = Array.new(20) { |i| {Variable.new("l#{i}"), Variable.new("r#{i}")} }
    solver = Solver.new
    solver.add(boxes[0][0] == 0)
    boxes.each_with_index do |(l, r), i|
      solver.add(r - l >= 10)
      solver.add((r - l == 10).strength(:medium))
      solver.add(boxes[i + 1][0] == r + 5) if i < boxes.size - 1
    end
    solver.update
    boxes.last[1].value.should eq(295.0)
  end
end

describe Solver do
  it "forgets variables once no constraint uses them" do
    x = Variable.new("x")
    y = Variable.new("y")
    solver = Solver.new
    both = solver.add(x + y == 10)
    only_x = solver.add(x >= 2)
    solver.add_edit(y, :weak)
    solver.@vars.size.should eq(2)
    solver.remove(both)
    solver.@vars.size.should eq(2)
    solver.remove_edit(y)
    solver.@vars.size.should eq(1)
    solver.remove(only_x)
    solver.@vars.should be_empty
  end

  it "restores the tableau after rejecting a constraint" do
    boxes = Array.new(10) { Variable.new }
    solver = Solver.new
    solver.add(boxes[0] >= 0)
    boxes.each_cons_pair { |a, b| solver.add(b >= a + 10) }
    solver.add(boxes[-1] <= 100)
    boxes.each { |b| solver.add((b == 0).strength(:weak)) }
    solver.update
    before = boxes.map(&.value)
    rows = -> { solver.@rows.each_with_index.compact_map { |row, id| row && "#{solver.@symbols[id]} = #{row}" }.to_a.sort }
    tableau = rows.call
    objective = solver.@objective.to_s
    expect_raises(UnsatisfiableConstraint) { solver.add(boxes[0] >= 20) }
    rows.call.should eq(tableau)
    solver.@objective.to_s.should eq(objective)
    solver.update
    boxes.map(&.value).should eq(before)
    solver.add(boxes[0] >= 5)
    solver.update
    boxes[-1].value.should eq(95.0)
  end

  it "dumps its state" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add(x >= 3)
    solver.add_edit(x, :weak)
    solver.suggest(x, 7)
    dump = solver.dump
    dump.should contain("Tableau")
    dump.should contain("x: v1, used by 2")
    dump.should contain("  x = 7.0")
    String.build { |io| solver.dump(io) }.should eq(dump)
  end

  it "reports the required constraints a rejected constraint conflicts with" do
    x = Variable.new("x")
    y = Variable.new("y")
    solver = Solver.new
    lower = solver.add(x >= 10)
    upper = solver.add(x <= 20)
    other = solver.add(y >= 0)
    solver.add((x == 15).strength(:weak))

    error = expect_raises(UnsatisfiableConstraint) { solver.add(x >= 30) }
    error.conflicts.should contain(upper)
    error.conflicts.should_not contain(other)

    error = expect_raises(UnsatisfiableConstraint) { solver.add(x == 5) }
    error.conflicts.should contain(lower)
    error.conflicts.should_not contain(other)
  end

  it "prefers any violation of a weaker level over one of a stronger level" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add((x == 10).strength(Strength.new(0, 1, 0)))
    2.times { solver.add((x == 0).strength(Strength.new(0, 0, 1000))) }
    solver.update
    x.value.should eq(10.0)
  end

  it "suggests several values at once" do
    width = Variable.new("width")
    height = Variable.new("height")
    solver = Solver.new
    solver.add(width >= 0)
    solver.add(height <= width)
    solver.add_edit(width)
    solver.add_edit(height, :weak)
    solver.suggest([{width, 50}, {height, 80}])
    solver.update
    width.value.should eq(50.0)
    height.value.should eq(50.0)

    expect_raises(UnknownEdit) { solver.suggest([{width, 70}, {Variable.new("z"), 1}]) }
    solver.update
    width.value.should eq(50.0)
  end

  it "yields the variables whose value changed" do
    x = Variable.new("x")
    y = Variable.new("y")
    solver = Solver.new
    solver.add(x == 1)
    solver.add(y == 0)
    changed = [] of String
    solver.update { |variable| changed << variable.name }
    changed.should eq(["x"])

    changed.clear
    solver.update { |variable| changed << variable.name }
    changed.should be_empty
  end

  it "removes the edit variable after an edit block" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add((x == 0).strength(:weak))
    solver.edit(x) do |edit|
      edit.variable.should be(x)
      edit.suggest(42)
      solver.update
      x.value.should eq(42.0)
    end
    solver.has_edit?(x).should be_false
    solver.update
    x.value.should eq(0.0)

    expect_raises(Exception, "stop") { solver.edit(x, :medium) { raise "stop" } }
    solver.has_edit?(x).should be_false
  end

  it "reuses the ids of removed constraints and variables" do
    solver = Solver.new
    3.times do
      x = Variable.new("x")
      constraint = solver.add(x >= 1)
      solver.remove(constraint)
    end
    solver.@symbols.size.should eq(3)
  end

  it "forgets edit variables on reset and accepts them again" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add(x >= 0)
    solver.add_edit(x, :strong)
    solver.suggest(x, 40)
    solver.reset

    expect_raises(UnknownEdit) { solver.suggest(x, 10) }
    expect_raises(UnknownEdit) { solver.remove_edit(x) }

    solver.add(x <= 100)
    solver.add_edit(x, :strong)
    solver.suggest(x, 120)
    solver.update
    x.value.should eq(100.0)
    solver.suggest(x, 30)
    solver.update
    x.value.should eq(30.0)
  end

  it "explains a rejection with a minimal set of conflicting constraints" do
    x = Variable.new("x")
    y = Variable.new("y")
    z = Variable.new("z")
    solver = Solver.new
    solver.add(x >= 0)
    solver.add(z <= 50)
    xy = solver.add(x + 10 <= y)
    yz = solver.add(y + 10 <= z)
    cap = solver.add(z <= 40)
    solver.add((x == 30).strength(:strong))

    explained = solver.explain(x >= 25)
    explained.size.should eq(3)
    explained.should contain(xy)
    explained.should contain(yz)
    explained.should contain(cap)
    solver.explain(x >= 15).should be_empty
    solver.explain((x >= 25).strength(:strong)).should be_empty
    solver.explain(x - x == 1).should be_empty
    solver.has?(x >= 25).should be_false
    solver.update
    x.value.should eq(20.0)
  end

  it "adds and removes several constraints at once" do
    x = Variable.new("x")
    y = Variable.new("y")
    solver = Solver.new
    low = x >= 10
    link = y == x + 5
    solver.add(low, link)
    solver.update
    y.value.should eq(15.0)
    solver.remove([low, link])
    solver.has?(low).should be_false
    solver.has?(link).should be_false
  end

  it "undoes a batch that fails" do
    x = Variable.new("x")
    solver = Solver.new
    cap = solver.add(x <= 10)
    low = x >= 0
    expect_raises(UnsatisfiableConstraint) { solver.add([low, x >= 20]) }
    solver.has?(low).should be_false
    solver.has?(cap).should be_true
    expect_raises(UnknownConstraint) { solver.remove(cap, low) }
    solver.has?(cap).should be_true
  end

  it "tightens the tolerance again after large constants leave" do
    x = Variable.new("x")
    solver = Solver.new
    far = solver.add(x <= 1.0e7)
    solver.add(x == 0)
    solver.remove(far)
    expect_raises(UnsatisfiableConstraint) { solver.add(x == 0.05) }
  end

  it "tightens the tolerance again after a large suggestion leaves" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add_edit(x, :strong)
    solver.suggest(x, 1.0e7)
    solver.remove_edit(x)
    solver.add(x == 0)
    expect_raises(UnsatisfiableConstraint) { solver.add(x == 0.05) }
  end

  it "explains a conflict along a long chain" do
    xs = Array.new(100) { |i| Variable.new("x#{i}") }
    solver = Solver.new
    chain = (0...xs.size - 1).map { |i| solver.add(xs[i] + 1 <= xs[i + 1]) }
    solver.add(xs[0] >= 0)
    noise = (0...xs.size).map { |i| solver.add(xs[i] <= 10_000 + i) }
    explained = solver.explain(xs[-1] <= 50)
    explained.size.should eq(chain.size + 1)
    chain.each { |constraint| explained.should contain(constraint) }
    noise.each { |constraint| explained.should_not contain(constraint) }
  end

  it "lists the constraints in the order they were added" do
    x = Variable.new("x")
    y = Variable.new("y")
    solver = Solver.new
    first = solver.add(x >= 0)
    second = solver.add((y == x).strength(:weak))
    solver.add_edit(x, :strong)
    solver.constraints.should eq([first, second])
    solver.remove(first)
    solver.constraints.should eq([second])
  end

  it "reads values without writing them into the variables" do
    x = Variable.new("x")
    other = Variable.new("other")
    first = Solver.new
    second = Solver.new
    first.add(x == 3)
    second.add(x == 8)
    first[x].should eq(3.0)
    second[x].should eq(8.0)
    first[other].should eq(0.0)
    x.value.should eq(0.0)
  end

  it "reads the value of an expression" do
    x = Variable.new("x")
    y = Variable.new("y")
    solver = Solver.new
    solver.add(x == 3, y == 4)
    solver[x + 2 * y - 1].should eq(10.0)
    x.value.should eq(0.0)
  end

  it "holds an edit variable at its solved value until the first suggestion" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add((x == 40).strength(:weak))
    solver.add_edit(x).should be(x)
    solver.update
    x.value.should eq(40.0)
    solver.suggest(x, 70)
    solver.update
    x.value.should eq(70.0)
  end

  it "edits an expression through a variable that stands for it" do
    left = Variable.new("left")
    width = Variable.new("width")
    solver = Solver.new
    solver.add(left == 100, (width == 200).strength(:weak))
    right = solver.add_edit(left + width)
    solver.has_edit?(right).should be_true
    solver[right].should eq(300.0)
    solver.suggest(right, 450)
    solver.update
    width.value.should eq(350.0)
    right.value.should eq(450.0)
    solver.constraints.size.should eq(2)
    solver.remove_edit(right)
    solver.has_edit?(right).should be_false
    solver.update
    width.value.should eq(200.0)
  end

  it "edits an expression in a block" do
    left = Variable.new("left")
    width = Variable.new("width")
    solver = Solver.new
    solver.add(left == 10, (width == 20).strength(:weak), width >= 5)
    solver.edit(left + width) do |edit|
      edit.suggest(0)
      solver.update
      width.value.should eq(5.0)
    end
    solver.update
    width.value.should eq(20.0)
    solver.constraints.size.should eq(3)
  end

  it "rejects a required expression edit" do
    x = Variable.new("x")
    solver = Solver.new
    expect_raises(BadRequiredStrength) { solver.add_edit(x + 1, :required) }
    solver.constraints.should be_empty
  end

  it "rejects suggestions that aren't finite before changing anything" do
    x = Variable.new("x")
    y = Variable.new("y")
    solver = Solver.new
    solver.add_edit(x)
    solver.add_edit(y)
    solver.suggest(x, 5)
    expect_raises(ArgumentError) { solver.suggest(x, Float64::NAN) }
    expect_raises(ArgumentError) { solver.suggest([{y, 3}, {x, Float64::INFINITY}]) }
    solver.update
    x.value.should eq(5.0)
    y.value.should eq(0.0)
  end

  it "solves constraints with tiny and huge coefficients" do
    x = Variable.new("x")
    y = Variable.new("y")
    solver = Solver.new
    solver.add(x * 1e-12 == 1)
    solver.add(y * 1e12 == 3e12)
    solver.update
    x.value.should be_close(1e12, 1.0)
    y.value.should be_close(3.0, 1e-9)
  end

  it "trades off scaled constraints in expression units" do
    x = Variable.new("x")
    solver = Solver.new
    solver.add((x * 1000 == 1000).strength(:weak))
    solver.add((x == 5).strength(:weak))
    solver.update
    x.value.should eq(1.0)
  end
end

# spec/stability_spec.cr
require "./spec_helper"

# A rectangle of four variables, each held by a weak edit like a window manager's stays.
private record Cell, x : Variable, y : Variable, width : Variable, height : Variable do
  def each_variable(& : Variable ->) : Nil
    yield x
    yield y
    yield width
    yield height
  end
end

# Rebuilds a nested split layout one window at a time, the way a tiling window manager
# does: every change replaces a container's constraints and re-suggests every stay. The
# rounding this piles up made the simplex cycle forever before stalls triggered a rebuild.
private class SplitLayout
  GAP = 4

  getter solver = Solver.new
  getter root : Cell
  getter columns = [] of Cell
  getter rows = [] of Array(Cell)
  @cells = [] of Cell
  @groups = {} of Int32 => Array(Constraint)

  def initialize(width : Int32, height : Int32)
    screen_width = @solver.add_edit(Variable.new, :strong)
    screen_height = @solver.add_edit(Variable.new, :strong)
    @solver.suggest(screen_width, width)
    @solver.suggest(screen_height, height)
    @root = cell
    @solver.add(@root.x == 0, @root.y == 0, @root.width == screen_width, @root.height == screen_height)
  end

  def add_column : Nil
    @columns << cell
    @rows << [] of Cell
    arrange(-1, @root, @columns, horizontal: true)
  end

  def add_row(column : Int32) : Nil
    @rows[column] << cell
    arrange(column, @columns[column], @rows[column], horizontal: false)
  end

  private def cell : Cell
    Cell.new(Variable.new, Variable.new, Variable.new, Variable.new).tap do |cell|
      cell.each_variable { |variable| @solver.add_edit(variable, :weak) }
      @cells << cell
    end
  end

  private def arrange(key : Int32, outer : Cell, children : Array(Cell), horizontal : Bool) : Nil
    @groups.delete(key).try { |old| @solver.remove(old) }
    constraints = [] of Constraint
    outer_start, outer_extent = horizontal ? {outer.x, outer.width} : {outer.y, outer.height}
    children.each_with_index do |child, index|
      start, extent = horizontal ? {child.x, child.width} : {child.y, child.height}
      if index == 0
        constraints << (start == outer_start)
      else
        previous = children[index - 1]
        constraints << (start == (horizontal ? previous.x + previous.width : previous.y + previous.height) + GAP)
      end
      constraints << (horizontal ? child.y == outer.y : child.x == outer.x)
      constraints << (horizontal ? child.height == outer.height : child.width == outer.width)
      constraints << (extent == (outer_extent - GAP * (children.size - 1)) * (1.0 / children.size)).strength(:medium)
      constraints << (extent == (horizontal ? children[index - 1].width : children[index - 1].height)).strength(:weak) if index > 0
    end
    last = children.last
    constraints << ((horizontal ? last.x + last.width : last.y + last.height) == outer_start + outer_extent)
    constraints.each { |constraint| @solver.add(constraint) }
    @groups[key] = constraints
    settle
  end

  private def settle : Nil
    @solver.update
    @cells.each { |cell| cell.each_variable { |variable| @solver.suggest(variable, variable.value) } }
  end
end

describe Solver do
  it "stays stable while a split layout is rebuilt window by window" do
    layout = SplitLayout.new(3840, 2160)
    2.times { layout.add_column }
    2.times { |column| 20.times { layout.add_row(column) } }
    layout.solver.update

    layout.columns.each_with_index do |column, index|
      column.x.value.should be_close(index * 1922.0, 1.0e-6)
      column.width.value.should be_close(1918.0, 1.0e-6)
      layout.rows[index].each_with_index do |row, position|
        row.x.value.should be_close(index * 1922.0, 1.0e-6)
        row.y.value.should be_close(position * 108.2, 1.0e-6)
        row.width.value.should be_close(1918.0, 1.0e-6)
        row.height.value.should be_close(104.2, 1.0e-6)
      end
    end
  end
end

import 'package:flutter_test/flutter_test.dart';
import 'package:lumin/shared/format.dart';

void main() {
  test('a loss puts the sign before the dollar', () {
    expect(formatPnl(-0.072, decimals: 4), r'-$0.0720');
    expect(formatPnl(-1234.5), r'-$1,234.50');
    expect(formatPnl(2.97), r'+$2.97');
  });

  test('position size drops zeros that carry nothing, and only those', () {
    expect(formatQty(0.017), '0.017');
    expect(formatQty(0.09), '0.09');
    expect(formatQty(250), '250');
    expect(formatQty(1.5), '1.5');
    expect(formatQty(12000), '12000');
    expect(formatQty(0.000123), '0.000123');
  });
}

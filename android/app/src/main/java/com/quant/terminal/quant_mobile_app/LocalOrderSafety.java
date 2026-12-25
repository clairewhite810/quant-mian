package com.quant.terminal.quant_mobile_app;

import java.math.BigDecimal;
import java.util.Map;

/** Validation for local broker order drafts and explicit full-auto executions. */
final class LocalOrderSafety {
    final String id, symbol, side, price, quantity;
    final boolean autoSubmit;
    final long expiresAt;

    static boolean isEtfSymbol(String symbol) {
        return symbol != null && symbol.matches("[15][0-9]{5}") &&
                (symbol.startsWith("51") || symbol.startsWith("159") ||
                 symbol.startsWith("588") || symbol.startsWith("56") ||
                 symbol.startsWith("15"));
    }

    LocalOrderSafety(Map<String, Object> args, long clock) {
        id = String.valueOf(args.get("id"));
        symbol = String.valueOf(args.get("symbol"));
        side = String.valueOf(args.get("side"));
        autoSubmit = Boolean.TRUE.equals(args.get("autoSubmit"));
        boolean validSymbol = symbol.matches("[036][0-9]{5}") || isEtfSymbol(symbol);
        if (args.get("id") == null || !id.matches("[A-Za-z0-9_-]{1,100}") || !validSymbol ||
                !(side.equals("buy") || side.equals("sell"))) {
            throw new IllegalArgumentException("仅支持明确方向的沪深代码草稿");
        }
        BigDecimal px;
        BigDecimal cap = null;
        int shares;
        try {
            px = new BigDecimal(String.valueOf(args.get("price")));
            Object rawCap = args.get("maxNotional");
            if (rawCap != null) {
                String capStr = String.valueOf(rawCap).trim();
                if (!capStr.isEmpty() && !capStr.equalsIgnoreCase("UNLIMITED")) {
                    cap = new BigDecimal(capStr);
                }
            }
            shares = new BigDecimal(String.valueOf(args.get("shares"))).intValueExact();
        } catch (RuntimeException error) {
            throw new IllegalArgumentException("价格、股数或金额上限无效");
        }
        int maxScale = isEtfSymbol(symbol) ? 3 : 2;
        if (px.signum() <= 0 || px.scale() > maxScale ||
                (cap != null && cap.signum() <= 0) ||
                shares <= 0 || shares % 100 != 0 ||
                (side.equals("buy") && symbol.startsWith("688") && shares < 200) ||
                (cap != null && px.multiply(BigDecimal.valueOf(shares)).compareTo(cap) > 0)) {
            throw new IllegalArgumentException("草稿超过手数、报价或本人设置的金额上限");
        }
        price = px.stripTrailingZeros().toPlainString();
        quantity = String.valueOf(shares);
        expiresAt = clock + 45000;
    }

    boolean expired(long clock) { return clock >= expiresAt; }

    static boolean equalNumber(String text, String expected) {
        try { return new BigDecimal(text.trim()).compareTo(new BigDecimal(expected)) == 0; }
        catch (RuntimeException error) { return false; }
    }
}

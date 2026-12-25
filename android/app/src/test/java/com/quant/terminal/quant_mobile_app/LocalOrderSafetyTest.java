package com.quant.terminal.quant_mobile_app;
import java.util.HashMap;
import java.util.Map;

/** Standalone checks: javac + java -ea, no device or broker required. */
public final class LocalOrderSafetyTest {
    private static Map<String,Object> valid() {
        Map<String,Object> args=new HashMap<>();
        args.put("id","test_1"); args.put("symbol","600000"); args.put("side","buy");
        args.put("price","4.00"); args.put("shares",100); args.put("maxNotional","1000");return args;
    }
    private static void reject(String key,Object value) {
        Map<String,Object> args=valid();args.put(key,value);
        try { new LocalOrderSafety(args,1000); throw new AssertionError("accepted invalid "+key); }
        catch(IllegalArgumentException expected) { }
    }
    public static void main(String[] unused) {
        LocalOrderSafety plan=new LocalOrderSafety(valid(),1000);
        if(plan.expired(45999)||!plan.expired(46000)||!plan.price.equals("4"))throw new AssertionError("expiry/price");
        reject("id",null);reject("symbol","00700");reject("side","short");reject("price","NaN");
        reject("price","4.001");reject("shares",150);reject("shares",100.1);reject("maxNotional","399");
        reject("symbol","688001");
        if(!LocalOrderSafety.equalNumber("4.00","4")||LocalOrderSafety.equalNumber("1,000","1000"))throw new AssertionError("readback");
        if(plan.autoSubmit)throw new AssertionError("default autoSubmit should be false");

        Map<String,Object> unlimitedArgs=valid();
        unlimitedArgs.put("shares",100000);
        unlimitedArgs.put("price","250.00");
        unlimitedArgs.put("maxNotional","UNLIMITED");
        LocalOrderSafety unlimitedPlan=new LocalOrderSafety(unlimitedArgs,1000);
        if(!unlimitedPlan.quantity.equals("100000"))throw new AssertionError("unlimited notional failed");

        Map<String,Object> nullCapArgs=valid();
        nullCapArgs.put("shares",50000);
        nullCapArgs.put("price","120.50");
        nullCapArgs.put("maxNotional",null);
        LocalOrderSafety nullCapPlan=new LocalOrderSafety(nullCapArgs,1000);
        if(!nullCapPlan.quantity.equals("50000"))throw new AssertionError("null maxNotional failed");

        Map<String,Object> etfArgs=valid();
        etfArgs.put("symbol","510300");
        etfArgs.put("price","1.235");
        etfArgs.put("maxNotional","UNLIMITED");
        etfArgs.put("autoSubmit",Boolean.TRUE);
        LocalOrderSafety etfPlan=new LocalOrderSafety(etfArgs,1000);
        if(!etfPlan.price.equals("1.235")||!etfPlan.autoSubmit)throw new AssertionError("etf 3-decimal/autoSubmit failed");

        System.out.println("Local order validation: 16 checks passed");
    }
}

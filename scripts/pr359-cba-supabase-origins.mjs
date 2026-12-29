// Historical trial projects remain excluded even if an inspection snapshot is wrong.
export const reviewedTrialOrigins = Object.freeze({
 staging: "https://iyuryuhaylhisjfcrwkz.supabase.co",
 production: "https://vvcdiqcyhaloxesvpppc.supabase.co",
});

// The owner selected this particular empty free project. A snapshot may
// describe it, but may not nominate a different project as approved. A
// replacement needs an explicit review of this pin and the runtime fence.
const reviewedLaunchOrigin = "https://wfsaitbkrxjufhihjyim.supabase.co";

export function origin(value,label){
 let parsed;
 try {
  if(typeof value!=="string"||value!==value.trim()||!value)throw new Error();
  parsed=new URL(value);
 } catch {
  throw new Error(label+" must be an explicit HTTPS origin");
 }
 if(parsed.protocol!=="https:"||parsed.username||parsed.password||parsed.pathname!=="/"||parsed.search||parsed.hash||
  (value!==parsed.origin&&value!==parsed.origin+"/"))
  throw new Error(label+" must be an explicit HTTPS origin");
 if(!/^[a-z0-9]{20}\.supabase\.co$/.test(parsed.hostname)||parsed.port)
  throw new Error(label+" must use the canonical Supabase project hostname");
 return parsed.origin;
}

export function cleanSupabaseOrigin(value) {
 const target=origin(value,"approved launch target");
 if(Object.values(reviewedTrialOrigins).includes(target)) throw new Error("Launch target cannot be either reviewed trial database");
 if(target!==reviewedLaunchOrigin) throw new Error("Launch target does not match the selected clean project");
 return target;
}

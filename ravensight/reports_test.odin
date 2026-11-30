package ravensight
import "core:encoding/json"
import "core:strings"
import "core:testing"
REPORT_TEST_PNG :: "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00"
Report_Recorded :: struct {status,reason:string, calls:int,}
report_record :: proc(user:rawptr,status,reason:string) {
 r:=(^Report_Recorded)(user);r.status=status=="complete" ? "complete" : status=="processing" ? "processing" : "";r.reason=reason;r.calls+=1
}
@(test)
test_report_consent_and_png_validation :: proc(t:^testing.T) {
 input:=Report_Input{client_id="fixture-001",message="Bug",png=transmute([]u8)string(REPORT_TEST_PNG)}
 r,reason:=create_report(input);testing.expect(t,r==nil && reason=="report_consent_required")
 input.consent=true;input.png=transmute([]u8)string("bad");r,reason=create_report(input);testing.expect(t,r==nil && reason=="invalid_report")
 input.png=transmute([]u8)string(REPORT_TEST_PNG);r,reason=create_report(input);testing.expect(t,r!=nil && reason=="");testing.expect(t,strings.contains(r.payload,`"sha256":"`));testing.expect(t,destroy_report(r))
}
@(test)
test_report_upload_binary_session_and_replay :: proc(t:^testing.T) {
 f:Fake;fake_init(&f);defer fake_destroy(&f)
 cl:=fake_client(t,&f,Config{disable_lifecycle_events=true});defer close_client(cl);core_want_session(&cl.core);boot_client(t,&f,cl)
 r,_:=create_report(Report_Input{client_id="fixture-001",message="Bug",png=transmute([]u8)string(REPORT_TEST_PNG),consent=true});defer destroy_report(r)
 recorded:Report_Recorded
 testing.expect(t,submit_report(cl,r,report_record,&recorded));testing.expect(t,!submit_report(cl,r,report_record,&recorded));testing.expect(t,!destroy_report(r))
 idx:=open_request(&f);testing.expect(t,has_header(f.requests[idx],"X-Session-Token: tok_1"))
 answer_next(t,&f,"/reports",201,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",200,`{"url":"https://files.ravensight.io/","fields":{"key":"fixture","Policy":"signed"}}`)
 idx=open_request(&f);upload:=f.requests[idx]
 testing.expect(t,strings.contains(upload.body,REPORT_TEST_PNG));testing.expect(t,!has_header(upload,"X-Session-Token: tok_1"));testing.expect(t,len(upload.headers)==1)
 answer(&f,idx,204)
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/finalize",202,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"processing"}`)
 testing.expect(t,recorded.status=="processing" && recorded.calls==1)
 testing.expect(t,submit_report(cl,r,report_record,&recorded))
 idx=open_request(&f);testing.expect(t,f.requests[idx].body=="")
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa",200,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"complete"}`)
 testing.expect(t,recorded.status=="complete" && recorded.calls==2)
 testing.expect_value(t,queue_len(cl),0)
}
@(test)
test_report_ambiguous_retry_and_session_fence :: proc(t:^testing.T) {
 f:Fake;fake_init(&f);defer fake_destroy(&f)
 cl:=fake_client(t,&f,Config{disable_lifecycle_events=true});defer close_client(cl);core_want_session(&cl.core);boot_client(t,&f,cl)
 r,_:=create_report(Report_Input{client_id="fixture-002",message="Bug",png=transmute([]u8)string(REPORT_TEST_PNG),consent=true});defer destroy_report(r)
 recorded:Report_Recorded;submit_report(cl,r,report_record,&recorded)
 answer_next(t,&f,"/reports",201,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",200,`{"url":"https://files.ravensight.io/","fields":{"key":"fixture"}}`)
 answer(&f,open_request(&f),0)
 testing.expect(t,!r.pending && !r.uploaded)
 testing.expect(t,submit_report(cl,r,report_record,&recorded))
 testing.expect_value(t,count_requests(&f,"/reports"),1)
 core_invalidate_session(&cl.core)
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa",200,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
 testing.expect(t,!r.pending && !submit_report(cl,r,report_record,&recorded))
}
@(test)
test_report_refuses_foreign_upload_and_control_injection :: proc(t:^testing.T) {
 for grant in ([]string{`{"url":"https://localhost/","fields":{"key":"x"}}`,`{"url":"https://files.ravensight.io@evil.test/","fields":{"key":"x"}}`,`{"url":"https://files.ravensight.io/","fields":{"file":"x"}}`,`{"url":"https://files.ravensight.io/","fields":{"key":"a\r\nheader"}}`}) {
  f:Fake;fake_init(&f)
  cl:=fake_client(t,&f,Config{disable_lifecycle_events=true});core_want_session(&cl.core);boot_client(t,&f,cl)
  r,_:=create_report(Report_Input{client_id="fixture-003",message="Bug",png=transmute([]u8)string(REPORT_TEST_PNG),consent=true})
  recorded:Report_Recorded;submit_report(cl,r,report_record,&recorded)
  answer_next(t,&f,"/reports",201,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
  answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",200,grant)
  testing.expect(t,recorded.reason=="invalid_upload" && !r.pending)
  testing.expect_value(t,open_request(&f),-1)
  destroy_report(r);close_client(cl);fake_destroy(&f)
 }
}
// The upload host check, version 1: testdata/upload-host-vectors.json is a
// byte identical copy of the platform's shared cases. Only Ravensight's own
// file host, or a storage host the API signs for today (by digest), passes.
UPLOAD_HOST_VECTORS :: #load("testdata/upload-host-vectors.json", string)
Upload_Host_Vectors :: struct {
 max_length: int, allowed: [dynamic]string, legacy: [dynamic]string, test_host, test_digest: string,
 cases: json.Array,
}
upload_host_vectors :: proc(t:^testing.T) -> Upload_Host_Vectors {
 parsed,err:=json.parse_string(UPLOAD_HOST_VECTORS,allocator=context.temp_allocator)
 testing.expect_value(t,err,json.Error.None)
 root,_:=parsed.(json.Object)
 v:Upload_Host_Vectors
 v.allowed=make([dynamic]string,context.temp_allocator);v.legacy=make([dynamic]string,context.temp_allocator)
 version,_:=root["version"].(json.Float);testing.expect_value(t,version,1)
 max,_:=root["maxLength"].(json.Float);v.max_length=int(max)
 allowed,_:=root["allowedHosts"].(json.Array);for a in allowed {s,_:=a.(json.String);append(&v.allowed,string(s))}
 legacy,_:=root["legacyHostSha256"].(json.Array);for a in legacy {s,_:=a.(json.String);append(&v.legacy,string(s))}
 host,_:=root["testLegacyHost"].(json.String);v.test_host=string(host)
 digest,_:=root["testLegacyHostSha256"].(json.String);v.test_digest=string(digest)
 v.cases,_=root["cases"].(json.Array)
 return v
}
@(test)
test_upload_host_shared_vectors :: proc(t:^testing.T) {
 v:=upload_host_vectors(t)
 testing.expect(t,len(v.cases)>40)
 legacy:=[1]string{v.test_digest}
 for c in v.cases {
  obj,_:=c.(json.Object)
  name,_:=obj["name"].(json.String);url,_:=obj["url"].(json.String);ok,_:=obj["ok"].(json.Boolean)
  _,got:=report_upload_host(string(url),v.allowed[:],legacy[:])
  testing.expectf(t,got==bool(ok),"%s: expected %v",name,ok)
 }
 testing.expect_value(t,report_sha256_hex(transmute([]u8)v.test_host),v.test_digest)
}
@(test)
test_upload_host_max_length :: proc(t:^testing.T) {
 v:=upload_host_vectors(t);base:="https://files.ravensight.io/"
 exact:=strings.concatenate({base,strings.repeat("a",v.max_length-len(base),context.temp_allocator)},context.temp_allocator)
 testing.expect_value(t,len(exact),v.max_length)
 host,ok:=report_upload_host(exact);testing.expect(t,ok && host=="files.ravensight.io")
 _,ok=report_upload_host(strings.concatenate({exact,"a"},context.temp_allocator));testing.expect(t,!ok)
}
@(test)
test_upload_host_built_in_lists_match_the_shared_file :: proc(t:^testing.T) {
 v:=upload_host_vectors(t)
 testing.expect_value(t,len(REPORT_UPLOAD_ALLOWED_HOSTS),len(v.allowed))
 testing.expect_value(t,len(REPORT_UPLOAD_LEGACY_HOST_SHA256),len(v.legacy))
 for h,i in v.allowed {if i<len(REPORT_UPLOAD_ALLOWED_HOSTS) {testing.expect_value(t,REPORT_UPLOAD_ALLOWED_HOSTS[i],h)}}
 for h,i in v.legacy {if i<len(REPORT_UPLOAD_LEGACY_HOST_SHA256) {testing.expect_value(t,REPORT_UPLOAD_LEGACY_HOST_SHA256[i],h)}}
 // The defaults are those lists: our host passes, the test legacy host does not.
 _,ok:=report_upload_host("https://files.ravensight.io/reports/");testing.expect(t,ok)
 _,ok=report_upload_host(strings.concatenate({"https://",v.test_host,"/"},context.temp_allocator));testing.expect(t,!ok)
}
UPLOAD_TEST_ACCEPTED :: [?]string{"https://files.ravensight.io/", "https://files.ravensight.io", "https://FILES.Ravensight.IO/reports/", "https://files.ravensight.io/reports/?X-Sig=abc%2Fdef", "https://Legacy-Store.Example.NET/k?x=1"}
@(test)
test_report_upload_our_host_and_legacy_digest_end_to_end :: proc(t:^testing.T) {
 v:=upload_host_vectors(t);legacy:=[1]string{v.test_digest}
 for grant_url in UPLOAD_TEST_ACCEPTED {
  f:Fake;fake_init(&f)
  cl:=fake_client(t,&f,Config{disable_lifecycle_events=true});core_want_session(&cl.core);boot_client(t,&f,cl)
  cl.report_upload_legacy_host_sha256=legacy[:]
  r,_:=create_report(Report_Input{client_id="fixture-004",message="Bug",png=transmute([]u8)string(REPORT_TEST_PNG),consent=true})
  recorded:Report_Recorded;testing.expect(t,submit_report(cl,r,report_record,&recorded))
  answer_next(t,&f,"/reports",201,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
  answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",200,strings.concatenate({`{"url":"`,grant_url,`","fields":{"key":"fixture","Policy":"signed"}}`},context.temp_allocator))
  idx:=open_request(&f)
  testing.expectf(t,idx>=0,"no upload sent for %s",grant_url)
  if idx>=0 {
   upload:=f.requests[idx]
   testing.expect_value(t,upload.path,grant_url)
   testing.expect(t,strings.contains(upload.body,REPORT_TEST_PNG));testing.expect(t,strings.contains(upload.body,`name="key"`))
   testing.expect(t,!has_header(upload,"X-Session-Token: tok_1"));testing.expect(t,len(upload.headers)==1)
   answer(&f,idx,204)
   answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/finalize",202,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"processing"}`)
   testing.expectf(t,recorded.status=="processing" && !r.pending,"%s",grant_url)
  }
  destroy_report(r);close_client(cl);fake_destroy(&f)
 }
}
@(test)
test_report_upload_refused_grant_sends_nothing :: proc(t:^testing.T) {
 refused:=[?]string{
  "https://upload.example.com/", "https://a.files.ravensight.io/", "https://files.ravensight.io.example.com/",
  "https://files.ravensight.io./", "https://files.ravensight.io@example.com/", "https://files.ravensight.io:443/",
  "https://files.ravensight.io/#x", "https://files.ravensight.io/a b", "http://files.ravensight.io/",
  "HTTPS://files.ravensight.io/", "https://legacy-store.example.net/", "https://localhost/", "https://127.0.0.1/",
  "https://[::1]/", "https:///", "",
 }
 for url in refused {
  f:Fake;fake_init(&f)
  cl:=fake_client(t,&f,Config{disable_lifecycle_events=true});core_want_session(&cl.core);boot_client(t,&f,cl)
  r,_:=create_report(Report_Input{client_id="fixture-005",message="Bug",png=transmute([]u8)string(REPORT_TEST_PNG),consent=true})
  recorded:Report_Recorded;submit_report(cl,r,report_record,&recorded)
  answer_next(t,&f,"/reports",201,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
  answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",200,strings.concatenate({`{"url":"`,url,`","fields":{"key":"x"}}`},context.temp_allocator))
  testing.expectf(t,recorded.reason=="invalid_upload" && !r.pending,"accepted %s",url)
  testing.expectf(t,open_request(&f)==-1,"sent an upload to %s",url)
  destroy_report(r);close_client(cl);fake_destroy(&f)
 }
}
@(test)
test_report_api_call_failure_stays_report_request_failed :: proc(t:^testing.T) {
 f:Fake;fake_init(&f);defer fake_destroy(&f)
 cl:=fake_client(t,&f,Config{disable_lifecycle_events=true});defer close_client(cl);core_want_session(&cl.core);boot_client(t,&f,cl)
 r,_:=create_report(Report_Input{client_id="fixture-008",message="Bug",png=transmute([]u8)string(REPORT_TEST_PNG),consent=true});defer destroy_report(r)
 recorded:Report_Recorded;submit_report(cl,r,report_record,&recorded)
 answer_next(t,&f,"/reports",201,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",302)
 testing.expect_value(t,recorded.reason,"report_request_failed")
 testing.expect_value(t,open_request(&f),-1)
}
// A redirect or any other answer outside 2xx to the storage upload itself is
// upload_failed, the code every SDK uses; it is never followed.
@(test)
test_report_upload_redirect_is_a_failed_upload :: proc(t:^testing.T) {
 for status in ([]int{301,302,303,307,308,0,400,403,500}) {
  f:Fake;fake_init(&f)
  cl:=fake_client(t,&f,Config{disable_lifecycle_events=true});core_want_session(&cl.core);boot_client(t,&f,cl)
  r,_:=create_report(Report_Input{client_id="fixture-007",message="Bug",png=transmute([]u8)string(REPORT_TEST_PNG),consent=true})
  recorded:Report_Recorded;submit_report(cl,r,report_record,&recorded)
  answer_next(t,&f,"/reports",201,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
  answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",200,`{"url":"https://files.ravensight.io/","fields":{"key":"x"}}`)
  answer_next(t,&f,"https://files.ravensight.io/",status)
  testing.expectf(t,recorded.reason=="upload_failed" && !r.pending && !r.uploaded,"status %d",status)
  testing.expectf(t,open_request(&f)==-1,"status %d sent another request",status)
  destroy_report(r);close_client(cl);fake_destroy(&f)
 }
}
UPLOAD_TEST_RETRY_HOSTS := [2]string{"files.ravensight.io", "other.ravensight.test"}
@(test)
test_report_upload_retry_goes_only_to_the_host_the_api_returned :: proc(t:^testing.T) {
 f:Fake;fake_init(&f);defer fake_destroy(&f)
 cl:=fake_client(t,&f,Config{disable_lifecycle_events=true});defer close_client(cl);core_want_session(&cl.core);boot_client(t,&f,cl)
 cl.report_upload_allowed_hosts=UPLOAD_TEST_RETRY_HOSTS[:]
 r,_:=create_report(Report_Input{client_id="fixture-006",message="Bug",png=transmute([]u8)string(REPORT_TEST_PNG),consent=true});defer destroy_report(r)
 recorded:Report_Recorded;testing.expect(t,submit_report(cl,r,report_record,&recorded))
 answer_next(t,&f,"/reports",201,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",200,`{"url":"https://files.ravensight.io/","fields":{"key":"x"}}`)
 answer_next(t,&f,"https://files.ravensight.io/",0)
 testing.expect(t,!r.pending && !r.uploaded)
 // The retry's grant names another allowed host: refused, nothing sent.
 testing.expect(t,submit_report(cl,r,report_record,&recorded))
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa",200,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",200,`{"url":"https://other.ravensight.test/","fields":{"key":"x"}}`)
 testing.expect(t,recorded.reason=="invalid_upload" && !r.pending)
 testing.expect_value(t,open_request(&f),-1)
 // The same host again, in any case, is the API's own address for this report.
 testing.expect(t,submit_report(cl,r,report_record,&recorded))
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa",200,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"pending"}`)
 answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/upload",200,`{"url":"https://FILES.ravensight.io/","fields":{"key":"x"}}`)
 idx:=open_request(&f)
 testing.expect(t,idx>=0)
 if idx>=0 {
  testing.expect_value(t,f.requests[idx].path,"https://FILES.ravensight.io/")
  answer(&f,idx,204)
  answer_next(t,&f,"/reports/aaaaaaaaaaaaaaaaaaaaaaaa/finalize",202,`{"id":"aaaaaaaaaaaaaaaaaaaaaaaa","status":"processing"}`)
  testing.expect(t,recorded.status=="processing" && !r.pending)
 }
}

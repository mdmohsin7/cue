import test from "node:test";
import assert from "node:assert/strict";
import {calendarPlan} from "../recall/calendar.ts";

test("preserves a Japanese timed event, explicit duration and location", () => {
  const raw = {title:"歯医者", location:"新宿", start_local:"2027-01-04T15:00", end_local:"2027-01-04T15:45", all_day:false};
  const event = calendarPlan(raw, "Asia/Tokyo");
  assert.equal(event.title, "歯医者");
  assert.equal(event.location, "新宿");
  assert.equal(event.start, Date.parse("2027-01-04T06:00Z"));
  assert.equal(event.end - event.start, 45*60000);
  assert.equal(calendarPlan({...raw,end_local:null}, "Asia/Tokyo").end - event.start, 3600000);
});
test("preserves all-day civil dates and exclusive end across a daylight saving change", () => {
  const raw = {title:"Congé", start_local:"2027-03-14", all_day:true};
  const event = calendarPlan(raw, "America/New_York");
  assert.equal(new Date(event.start).toISOString(), "2027-03-14T00:00:00.000Z");
  assert.equal(new Date(event.end).toISOString(), "2027-03-15T00:00:00.000Z");
});
test("rejects missing dates, ambiguous local clocks, imaginary days and reversed ranges", () => {
  const raw = {title:"打ち合わせ", all_day:false};
  for (const start_local of ["", "2027-02-30T03:00", "2027-03-14T02:30", "2027-11-07T01:30"])
    assert.equal(calendarPlan({...raw,start_local}, "America/New_York"), null);
  assert.equal(calendarPlan({...raw,start_local:"2027-02-01T12:00",end_local:"2027-02-01T11:00"},"UTC"),null);
});

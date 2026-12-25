import { defineFacet } from "@earendil-works/pi-roam/v1";
import { Components, componentOf } from "@earendil-works/pi-roam/v1/web";
import { RailRowView } from "@earendil-works/pi-roam/v1/web/coding";

export default defineFacet((_host, self) => {
  self.contribute(Components, [componentOf(RailRowView, ({ row }) => <div data-their-row="">{row.name}</div>, { replaces: true })]);
});

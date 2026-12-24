import { defineFacet } from "@earendil-works/pi-roam/v1";
import { Project } from "@earendil-works/pi-roam/v1/coding";
import { CodingRailRows } from "@earendil-works/pi-roam/v1/web/coding";

export default defineFacet((_host, self) => {
  self.contribute(CodingRailRows, [{ kind: Project.name, icon: () => <span data-theirs="">Z</span> }]);
});

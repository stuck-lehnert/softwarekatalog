# Mirror the module's installed package shape, including the inherited internal
# COM property. Do not define WinGet's actual type name in the test session.
if (-not ('Softwarekatalog.Tests.InstalledCatalogPackage' -as [type])) {
    Add-Type -TypeDefinition @'
namespace Softwarekatalog.Tests
{
    public class CatalogPackage
    {
        internal CatalogPackageMetadata CatalogPackageCOM { get; private set; }
        public string Id { get; private set; }

        protected CatalogPackage(string id, string[] productCodes)
        {
            Id = id;
            CatalogPackageCOM = new CatalogPackageMetadata { InstalledVersion = new VersionMetadata { ProductCodes = productCodes } };
        }
    }

    public sealed class InstalledCatalogPackage : CatalogPackage
    {
        public InstalledCatalogPackage(string id, string[] productCodes) : base(id, productCodes) { }

        public string InstalledVersion { get { return "1.0.0"; } }
        public bool IsUpdateAvailable { get { return false; } }
    }

    internal sealed class CatalogPackageMetadata
    {
        public VersionMetadata InstalledVersion { get; set; }
    }

    internal sealed class VersionMetadata
    {
        public string[] ProductCodes { get; set; }
    }
}
'@
}

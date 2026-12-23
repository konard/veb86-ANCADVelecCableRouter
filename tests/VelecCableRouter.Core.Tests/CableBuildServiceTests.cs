using System;
using System.Linq;
using VelecCableRouter.Core.Geometry;
using VelecCableRouter.Core.Model;
using VelecCableRouter.Core.Reporting;
using VelecCableRouter.Core.XData;
using Xunit;
using static VelecCableRouter.Core.Tests.TestData;

namespace VelecCableRouter.Core.Tests
{
    public class CableBuildServiceTests
    {
        private static RawEntity[] TwoSuperLines() => new[]
        {
            Line("ОПС", P(0, 0), P(30, 0)),
            Line("ЭС", P(0, 10), P(30, 10), "Трассы ЭС"),
            Head("ППК-1", P(0, 0), "ОПС"),
            Device("ИП-1", P(15, 0), "ОПС", "ППК-1", "ШС1"),
            Device("ИП-2", P(30, 0), "ОПС", "ППК-1", "ШС1"),
            Head("ЩР-1", P(0, 10), "ЭС"),
            Device("Св-1", P(30, 10), "ЭС", "ЩР-1", "Гр.1"),
        };

        [Fact]
        public void Issue11_ElectricalBlocksWithoutSystemTypeRouteAtTheirBoundaries()
        {
            // Rounded DXF coordinates. The second consumer has no name, the head has no conn fields.
            var head = Header("Electrical");
            head.AddRange(new[] { XDataValue.Str("NMO_BaseName"), XDataValue.Str("ЩР1") });
            var connection = new[]
            {
                XDataValue.Str("conn_1_SL"), XDataValue.Str("ЭМ"),
                XDataValue.Str("conn_1_HeadDev"), XDataValue.Str("ЩР1"),
                XDataValue.Str("conn_1_HeadGroup"), XDataValue.Str("1"),
            };
            var load = Header("Electrical");
            load.AddRange(connection);
            var namedLoad = Header("Electrical");
            namedLoad.AddRange(new[] { XDataValue.Str("NMO_BaseName"), XDataValue.Str("OTOR") });
            namedLoad.AddRange(connection);
            var line = Header("SuperLine");
            line.AddRange(new[] { XDataValue.Str("SL_Name"), XDataValue.Str("ЭМ"),
                XDataValue.Str("SL_MountingMethod"), XDataValue.Str("в трубе") });

            var result = CableBuildService.Build(new[]
            {
                RawEntity.Block("2A4", P(2208.664, 1267.080), namedLoad,
                    extents: new Bounds2D(2201.927, 1253.436, 2215.401, 1267.080)),
                RawEntity.Block("2AB", P(2230.944, 1267.080), load,
                    extents: new Bounds2D(2224.207, 1253.436, 2237.681, 1267.080)),
                RawEntity.Block("2E3", P(2219.751, 1208.564), head,
                    extents: new Bounds2D(2208.376, 1203.429, 2231.127, 1213.699)),
                RawEntity.Line("304", P(2208.664, 1253.436), P(2211.048, 1213.699), line),
                RawEntity.Line("305", P(2230.944, 1253.436), P(2230.944, 1231.945), line),
                RawEntity.Line("306", P(2230.944, 1231.945), P(2210.029, 1230.691), line),
            });

            var report = Assert.Single(result.SuperLines);
            Assert.Equal(2, Assert.Single(report.Groups).Devices.Count);
            Assert.Equal(0, report.ErrorCount);
            Assert.Equal(3, report.Cables.Count);
            Assert.All(report.Cables, cable =>
            {
                Assert.Equal("ЩР1.1", cable.FeederName);
                Assert.Equal("в трубе", cable.MountingMethod);
            });
            var points = report.Cables.SelectMany(c => c.Points).ToList();
            Assert.Contains(P(2219.751, 1208.564), points);
            Assert.Contains(P(2208.664, 1267.080), points);
            Assert.Contains(P(2230.944, 1267.080), points);
        }

        [Fact]
        public void Issue11_ExplicitSystemTypeOverridesElectricalDefault()
        {
            var data = Header("Electrical");
            data.AddRange(new[] { XDataValue.Str("SYSTEMTYPE"), XDataValue.Str("Cable") });
            Assert.Empty(DrawingModelReader.Read(new[] { RawEntity.Block("B", P(0, 0), data) }).Devices);
        }

        [Fact]
        public void Issue8_SplitsAtMethodChangeAndListsFeedersOnlyOnTraversedObjects()
        {
            RawEntity Section(string handle, int start, int end, string method)
            {
                var data = Header("SuperLine");
                data.AddRange(new[] { XDataValue.Str("SL_Name"), XDataValue.Str("ОПС"),
                    XDataValue.Str("SL_MountingMethod"), XDataValue.Str(method) });
                return RawEntity.Line(handle, P(start, 0), P(end, 0), data);
            }

            var first = Section("A", 0, 4, "Лоток");
            var result = CableBuildService.Build(new[]
            {
                first, Section("B", 4, 10, "Лоток"), Section("C", 15, 10, "Канал"), Section("D", 15, 20, "Канал"),
                Head("ЩО1", P(0, 0), "ОПС"),
                Device("С1", P(15, 0), "ОПС", "ЩО1", "1"),
                Device("С2", P(10, 0), "ОПС", "ЩО1", "2"),
            });

            var routes = result.Cables.ToList();
            Assert.Equal(new[] { 10.0, 5.0, 10.0 }, routes.Select(c => c.Length));
            var records = routes.Select(c => BobrovXData.Parse(BobrovXData.BuildCable(c, Guid.NewGuid()))).ToList();
            Assert.All(records, r => Assert.True(r.IsTemplate("Cable")));
            Assert.Equal(new[] { "ЩО1.1", "ЩО1.1", "ЩО1.2" }, records.Select(r => r.GetText("CABLE_Name")));
            Assert.Equal(new[] { "1", "2", "1" }, records.Select(r => r.GetText("CABLE_Segment")));
            Assert.Equal(new[] { "Лоток", "Канал", "Лоток" }, records.Select(r => r.GetText("CABLE_MountingMethod")));

            var feeders = result.FeedersByHandle();
            Assert.Equal(new[] { "ЩО1.1", "ЩО1.2" }, feeders["B"]);
            Assert.Equal("ЩО1.1", Assert.Single(feeders["C"]));
            Assert.Empty(feeders["D"]);
            var updated = BobrovXData.AddFeeders(first.XData, feeders["A"]);
            Assert.Equal("ЩО1.1;ЩО1.2", BobrovXData.Parse(updated).GetText("SL_VSListCable"));
            Assert.Equal(updated, BobrovXData.AddFeeders(updated, feeders["A"]));
        }

        [Fact]
        public void EachSuperLine_IsProcessedIndependently()
        {
            var result = CableBuildService.Build(TwoSuperLines());

            Assert.Equal(new[] { "ОПС", "ЭС" }, result.SuperLines.Select(s => s.Name));
            var ops = result.SuperLines[0];
            Assert.Equal(3, ops.VertexCount);
            Assert.Equal(2, ops.EdgeCount);
            Assert.Equal(new[] { P(0, 0), P(30, 0) }, Assert.Single(ops.Cables).Points);
            var es = Assert.Single(result.SuperLines[1].Cables);
            Assert.Equal(new[] { P(0, 10), P(30, 10) }, es.Points);
            Assert.Equal("Трассы ЭС", es.Layer);
            Assert.Equal("Гр.1", es.GroupName);
            Assert.Equal(0, ops.ErrorCount + ops.WarningCount);
            Assert.Empty(result.Diagnostics);
        }

        [Fact]
        public void SchemaFromIssue6_BuildsCableFromPaletteFields()
        {
            var routeXData = Header("SuperLine");
            routeXData.AddRange(new[] { XDataValue.Str("SL_Name"), XDataValue.Str("СВН") });
            var headXData = Header("VCAM");
            headXData.AddRange(new[]
            {
                XDataValue.Str("NMO_Prefix"), XDataValue.Str("Шкаф "),
                XDataValue.Str("NMO_BaseName"), XDataValue.Str("СВН"),
                XDataValue.Str("NMO_Suffix"), XDataValue.Str("-01"),
                XDataValue.Str("NMO_Affix"), XDataValue.Str(".А"),
            });
            var cameraXData = Header("VCAM");
            cameraXData.AddRange(new[]
            {
                XDataValue.Str("SYSTEMTYPE"), XDataValue.Str("Device"),
                XDataValue.Str("NMO_BaseName"), XDataValue.Str("Камера-1"),
                XDataValue.Str("conn_1_SL"), XDataValue.Str("СВН"),
                XDataValue.Str("conn_1_HeadDev"), XDataValue.Str("Шкаф СВН-01.А"),
                XDataValue.Str("conn_1_HeadGroup"), XDataValue.Str("Гр.1"),
            });
            var start = P(33319.661, 20013.493);
            var end = P(33349.661, 20013.493);

            var result = CableBuildService.Build(new[]
            {
                RawEntity.Line("108E", start, end, routeXData),
                RawEntity.Block("108F", start, headXData),
                RawEntity.Block("1090", end, cameraXData),
            });

            var report = Assert.Single(result.SuperLines);
            var cable = Assert.Single(report.Cables);
            Assert.Equal("СВН", cable.SuperLineName);
            Assert.Equal("Шкаф СВН-01.А", cable.HeadDeviceName);
            Assert.Equal("Гр.1", cable.GroupName);
            Assert.Equal(new[] { start, end }, cable.Points);
            Assert.Empty(result.Diagnostics);
            Assert.Empty(report.Diagnostics);
        }

        [Fact]
        public void CableXData_FollowsContract()
        {
            var cable = CableBuildService.Build(TwoSuperLines()).Cables.First();
            var record = BobrovXData.Parse(BobrovXData.BuildCable(cable, Guid.NewGuid()));

            Assert.Equal(BobrovXDataFormat.V2, record.Format);
            Assert.True(record.IsTemplate(BobrovXData.TemplateCable));
            Assert.Equal("ОПС", record.GetString("NMO_Name"));
            Assert.Equal("ОПС", record.GetString("SuperLineName"));
            Assert.Equal("ППК-1", record.GetString("HeadDeviceName"));
            Assert.Equal("ШС1", record.GetString("GroupName"));
        }

        [Fact]
        public void Report_ListsSuperLinesGroupsAndTotals()
        {
            var lines = ReportFormatter.Format(CableBuildService.Build(TwoSuperLines()), 2);

            Assert.Contains("Суперлиния «ОПС»: вершин 3, рёбер 2, групп 1, кабелей 1, предупреждений 0, ошибок 0.", lines);
            Assert.Contains("  Группа «ППК-1» / «ШС1»: устройств 2, полилиний 1, длина 30.", lines);
            Assert.Equal("Итого: суперлиний 2, кабелей 2, предупреждений 0, ошибок 0.", lines.Last());
        }

        [Fact]
        public void Report_ShowsDiagnosticsWithHandles()
        {
            var lost = Device("ИП-9", P(90, 90), "ОПС", "ППК-1", "ШС1");
            var result = CableBuildService.Build(TwoSuperLines().Append(lost));
            var lines = ReportFormatter.Format(result, 1);

            Assert.Contains(lines, l => l.StartsWith("  Ошибка: ", StringComparison.Ordinal) && l.Contains("ИП-9") && l.Contains("[handle " + lost.Handle + "]"));
            Assert.EndsWith("кабелей 2 (создано 1), предупреждений 0, ошибок 1.", lines.Last());
        }

        [Fact]
        public void DeviceOfSuperLineOutsideSelection_IsReported()
        {
            var result = CableBuildService.Build(TwoSuperLines().Append(Device("ИП-5", P(5, 5), "СКС", "К-1", "1")));
            Assert.Contains(result.Diagnostics, d => d.Severity == DiagnosticSeverity.Warning && d.Message.Contains("СКС"));
        }

        [Fact]
        public void NoSuperLines_IsReported()
        {
            var result = CableBuildService.Build(new[] { Head("ППК-1", P(0, 0), "ОПС") });
            Assert.Empty(result.SuperLines);
            Assert.Contains(result.Diagnostics, d => d.Message.Contains("нет трасс"));
        }

        [Fact]
        public void LargeTolerance_ConnectsDistantDevice()
        {
            var entities = new[]
            {
                Line("ОПС", P(0, 0), P(30, 0)),
                Head("ППК-1", P(0, 0), "ОПС"),
                Device("ИП-1", P(15, 2), "ОПС", "ППК-1", "ШС1"),
            };

            Assert.Equal(1, CableBuildService.Build(entities).SuperLines[0].ErrorCount);
            var report = CableBuildService.Build(entities, new CableBuildOptions { Epsilon = 3 }).SuperLines[0];
            Assert.Equal(0, report.ErrorCount);
            Assert.Equal(new[] { P(0, 0), P(15, 2) }, Assert.Single(report.Cables).Points);
        }

        [Theory]
        [InlineData(0)]
        [InlineData(-1)]
        [InlineData(double.NaN)]
        [InlineData(double.PositiveInfinity)]
        public void InvalidTolerance_Throws(double epsilon)
        {
            Assert.Throws<ArgumentOutOfRangeException>(() => CableBuildService.Build(TwoSuperLines(), new CableBuildOptions { Epsilon = epsilon }));
        }

        [Fact]
        public void DebugLayerNames_AreSanitized()
        {
            Assert.Equal("VELEC_DEBUG_ОПС", DebugLayers.ForSuperLine("ОПС"));
            Assert.Equal("VELEC_DEBUG_A_B_C", DebugLayers.ForSuperLine("A/B:C"));
            Assert.True(DebugLayers.IsDebugLayer("velec_debug_x"));
            Assert.False(DebugLayers.IsDebugLayer("Трассы"));
            Assert.True(DebugLayers.ForSuperLine(new string('x', 400)).Length <= 255);
        }

        [Fact]
        public void DebugPlan_DrawsVerticesEdgesAndErrorMarkers()
        {
            var entities = TwoSuperLines().Append(Device("ИП-9", P(90, 90), "ОПС", "ППК-1", "ШС1")).ToArray();
            var report = CableBuildService.Build(entities).SuperLines[0];
            var drawing = DebugGeometryPlanner.Plan(report, 0.5);

            Assert.Equal("VELEC_DEBUG_ОПС", drawing.LayerName);
            Assert.Equal(report.VertexCount + 1, drawing.Circles.Count);
            Assert.Equal(report.VertexCount, drawing.Circles.Count(c => c.Color == DebugColors.Green)); // all vertices are device vertices here
            Assert.Equal(report.EdgeCount + 2, drawing.Lines.Count);
            var text = Assert.Single(drawing.Texts);
            Assert.Contains("ИП-9", text.Text);
            Assert.Equal(DebugColors.Red, text.Color);
        }
    }
}

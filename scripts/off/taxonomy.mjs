// Rules for turning an OpenFoodFacts product into grocery-store tags.
// Everything that decides *what* a product is tagged lives here; export.mjs
// only does I/O. Edit freely and re-run.
//
// Tag format: "<facet>:<path>", where path segments are separated by "/".
// e.g. "category:pantry/soup", "diet:vegetarian/vegan", "origin:europe/france"

// ---------------------------------------------------------------------------
// category (exactly one per product)
//
// OFF categories form a DAG and every product lists *all* of its ancestors:
// a canned tomato soup is en:plant-based-foods, en:canned-foods, en:meals,
// en:soups, en:canned-soups, ... We pick one aisle by walking this list in
// order: the first row with any matching OFF category wins. So specific rows
// must come before general ones, and rows that should "claim" a product
// (frozen, baby) come first.
// ---------------------------------------------------------------------------
export const AISLES = [
	// baby & health first: these shouldn't be pulled into regular aisles
	['baby/food', 'en:baby-foods', 'en:baby-milks', 'en:baby-cereals'],
	['snacks/bars/protein', 'en:protein-bars'],
	['health/protein', 'en:protein-powders', 'en:protein-shakes', 'en:bodybuilding-supplements'],
	['health/supplements', 'en:dietary-supplements', 'en:meal-replacements'],

	// frozen: anything frozen lives in the freezer aisle
	['frozen/pizza', 'en:frozen-pizzas', 'en:frozen-pizzas-and-pies'],
	['frozen/ice-cream', 'en:ice-creams', 'en:ice-creams-and-sorbets', 'en:ice-cream-tubs', 'en:sorbets', 'en:frozen-desserts'],
	['frozen/meals', 'en:frozen-ready-made-meals', 'en:frozen-meals'],
	['frozen/potatoes', 'en:frozen-fried-potatoes', 'en:frozen-french-fries'],
	['frozen/fruit', 'en:frozen-fruits'],
	['frozen/vegetables', 'en:frozen-vegetables', 'en:frozen-plant-based-foods'],
	['frozen/seafood', 'en:frozen-seafood', 'en:frozen-fishes'],
	['frozen/meat', 'en:frozen-meats', 'en:frozen-poultry'],
	['frozen', 'en:frozen-foods'],

	// soup is soup, whether canned, boxed or dried: "canned" is packaging
	['pantry/soup', 'en:canned-soups', 'en:soups', 'en:dehydrated-soups', 'en:vegetable-soups'],
	['pantry/stock', 'en:broths', 'en:bouillon-cubes', 'en:dehydrated-broths', 'en:stocks'],

	// chilled prepared foods (before meat, since meals-with-chicken etc. overlap)
	['prepared/fresh-pasta', 'en:fresh-pasta', 'en:stuffed-pastas', 'en:ravioli', 'en:tortellini'],
	['prepared/pizza', 'en:pizzas', 'en:pizzas-pies-and-quiches', 'en:quiches'],
	['prepared/sandwiches', 'en:sandwiches'],
	['prepared/salads', 'en:prepared-salads', 'en:salads'],
	['prepared/dips', 'en:hummus', 'en:guacamole', 'en:tzatziki', 'en:dips'],
	['pantry/canned/meals', 'en:canned-meals'],
	['prepared/meals', 'en:meals-with-meat', 'en:meals-with-chicken', 'en:poultry-meals', 'en:beef-dishes',
		'en:pasta-dishes', 'en:rice-dishes', 'en:prepared-lasagne', 'en:microwave-meals', 'en:combination-meals',
		'en:stews', 'en:dried-meals'],

	// canned / jarred
	['pantry/canned/tomatoes', 'en:canned-tomatoes', 'en:canned-tomato-products', 'en:tomato-pastes', 'en:tomato-purees', 'en:passata', 'en:tomatoes'],
	['pantry/canned/beans', 'en:baked-beans-in-tomato-sauce', 'en:baked-beans', 'en:canned-legumes', 'en:canned-common-beans', 'en:canned-chickpeas'],
	['pantry/canned/fish', 'en:canned-fishes', 'en:canned-tunas', 'en:canned-sardines', 'en:tunas-in-oil', 'en:tuna-in-olive-oil', 'en:canned-seafood'],
	['pantry/canned/fruit', 'en:canned-fruits', 'en:fruits-in-syrup', 'en:compotes', 'en:applesauces', 'en:apple-compotes'],
	['pantry/canned/meat', 'en:canned-meats'],
	['pantry/canned/vegetables', 'en:canned-vegetables', 'en:canned-plant-based-foods'],
	['pantry/canned', 'en:canned-foods'],

	// alcohol
	['beverages/alcohol-free', 'en:non-alcoholic-beers', 'en:non-alcoholic-wines'],
	['alcohol/beer', 'en:beers'],
	['alcohol/cider', 'en:ciders'],
	['alcohol/wine', 'en:wines', 'en:sparkling-wines', 'en:red-wines', 'en:white-wines'],
	['alcohol/spirits', 'en:hard-liquors', 'en:distilled-beverages', 'en:whisky', 'en:eaux-de-vie', 'en:liqueurs'],
	['alcohol', 'en:alcoholic-beverages'],

	// dairy & eggs (plant milks live here too, that's where shoppers look)
	['dairy-eggs/plant-milk', 'en:plant-based-milk-alternatives', 'en:milk-substitutes', 'en:oat-based-drinks',
		'en:almond-based-drinks', 'en:soy-based-drinks', 'en:nut-based-drinks', 'en:legume-based-drinks'],
	['dairy-eggs/yogurt/plant-based', 'en:non-dairy-yogurts'],
	['dairy-eggs/yogurt/greek', 'en:greek-style-yogurts'],
	['dairy-eggs/yogurt', 'en:yogurts', 'en:skyrs', 'en:kefir', 'en:fermented-milk-drinks', 'en:quarks'],
	['dairy-eggs/cheese/plant-based', 'en:cheese-substitutes'],
	['dairy-eggs/cheese/cheddar', 'en:cheddar-cheese'],
	['dairy-eggs/cheese/mozzarella', 'en:mozzarella'],
	['dairy-eggs/cheese/parmesan', 'en:parmigiano-reggiano', 'en:grana-padano', 'en:parmesan'],
	['dairy-eggs/cheese/cream-cheese', 'en:cream-cheeses', 'en:cheese-spreads'],
	['dairy-eggs/cheese/cottage', 'en:cottage-cheeses'],
	['dairy-eggs/cheese/gouda', 'en:gouda'],
	['dairy-eggs/cheese/feta', 'en:feta'],
	['dairy-eggs/cheese', 'en:cheeses'],
	['dairy-eggs/butter', 'en:butters', 'en:margarines', 'en:spreadable-fats', 'en:dairy-spreads'],
	['dairy-eggs/cream', 'en:creams', 'en:sour-creams', 'en:plant-based-creams', 'en:creamer', 'en:half-milk-and-half-cream'],
	['dairy-eggs/eggs', 'en:chicken-eggs', 'en:eggs'],
	['bakery/cakes', 'en:christmas-puddings'],
	['dairy-eggs/desserts', 'en:dairy-desserts', 'en:puddings'],
	['dairy-eggs/milk', 'en:milks', 'en:flavoured-milks', 'en:chocolate-milks', 'en:lactose-free-milk', 'en:evaporated-milks', 'en:buttermilks', 'en:dairy-drinks'],

	// meat & seafood
	['meat/alternatives', 'en:meat-alternatives', 'en:meat-analogues', 'en:tofu'],
	['snacks/jerky', 'en:jerky', 'en:dried-meats'],
	['meat/bacon', 'en:bacons', 'en:bacon'],
	['meat/sausages', 'en:sausages', 'en:smoked-sausages'],
	['meat/deli/ham', 'en:hams', 'en:white-hams'],
	['meat/deli/salami', 'en:salami', 'en:cured-sausages'],
	['meat/poultry/breaded', 'en:poultry-nuggets', 'en:chicken-nuggets', 'en:breaded-chicken'],
	['meat/poultry', 'en:chicken-breasts', 'en:chickens', 'en:turkeys', 'en:poultries', 'en:chicken-and-its-products', 'en:turkey-and-its-products'],
	['meat/beef', 'en:ground-beef', 'en:beef', 'en:beef-and-its-products'],
	['meat/pork', 'en:pork', 'en:pork-and-its-products'],
	['meat/lamb', 'en:lamb', 'en:lamb-meat'],
	['meat/deli', 'en:prepared-meats'],
	['meat', 'en:meats'],
	['seafood/smoked', 'en:smoked-salmons', 'en:smoked-fishes'],
	['seafood/shellfish', 'en:shrimps', 'en:crustaceans', 'en:mussels', 'en:molluscs'],
	['seafood/fish', 'en:fish-fillets', 'en:salmons', 'en:breaded-fish', 'en:fatty-fishes', 'en:fish-preparations', 'en:fishes'],
	['seafood', 'en:seafood', 'en:fishes-and-their-products'],

	// pantry
	['pantry/noodles/instant', 'en:instant-noodles'],
	['pantry/noodles', 'en:noodles', 'en:rice-noodles'],
	['pantry/pasta', 'en:dry-pastas', 'en:spaghetti', 'en:penne', 'en:durum-wheat-pasta', 'en:cereal-pastas', 'en:pastas'],
	['breakfast/oats', 'en:rolled-oats', 'en:porridge', 'en:oat-flakes'],
	['pantry/rice-grains', 'en:rices', 'en:quinoa', 'en:couscous', 'en:bulgur', 'en:cereal-semolinas'],
	['pantry/legumes', 'en:lentils', 'en:chickpeas', 'en:common-beans', 'en:pulses', 'en:legume-seeds', 'en:legumes'],
	['pantry/sauces/pasta', 'en:pasta-sauces', 'en:pestos', 'en:tomato-sauces'],
	['pantry/sauces/cooking', 'en:meal-sauces', 'en:cooking-sauces', 'en:curry-sauces', 'en:dehydrated-sauces'],
	['pantry/condiments/ketchup', 'en:ketchup'],
	['pantry/condiments/mustard', 'en:dijon-mustards', 'en:mustards'],
	['pantry/condiments/mayonnaise', 'en:mayonnaises'],
	['pantry/condiments/hot-sauce', 'en:hot-sauces', 'en:chili-sauces'],
	['pantry/condiments/bbq', 'en:barbecue-sauces'],
	['pantry/condiments/soy-sauce', 'en:soy-sauces'],
	['pantry/condiments/dressings', 'en:salad-dressings'],
	['pantry/oil-vinegar/olive-oil', 'en:extra-virgin-olive-oils', 'en:virgin-olive-oils', 'en:olive-oils'],
	['pantry/oil-vinegar/vinegar', 'en:balsamic-vinegars', 'en:vinegars'],
	['pantry/oil-vinegar', 'en:vegetable-oils', 'en:fruit-and-fruit-seed-oils', 'en:cooking-oils'],
	['pantry/spices', 'en:spice-mix', 'en:spices', 'en:herbs-and-spices', 'en:salts', 'en:herbs'],
	['pantry/spreads/honey', 'en:honeys'],
	['pantry/spreads/peanut-butter', 'en:peanut-butters'],
	['pantry/spreads/nut-butter', 'en:nut-butters'],
	['pantry/spreads/chocolate', 'en:cocoa-and-hazelnuts-spreads', 'en:hazelnut-spreads', 'en:chocolate-spreads'],
	['pantry/spreads/jam', 'en:jams', 'en:marmalades', 'en:berry-jams', 'en:fruit-and-vegetable-preserves', 'en:fruit-jellies'],
	['pantry/syrups', 'en:maple-syrups', 'en:simple-syrups', 'en:flavoured-syrups', 'en:syrups'],
	['pantry/baking/flour', 'en:wheat-flours', 'en:cereal-flours', 'en:flours'],
	['pantry/baking/mixes', 'en:cake-mixes', 'en:baking-mixes', 'en:dessert-mixes', 'en:pie-dough'],
	['pantry/baking/decorations', 'en:baking-decorations'],
	['pantry/baking/sugar', 'en:sugars', 'en:sweeteners'],
	['pantry/baking', 'en:pastry-helpers', 'en:gelatin'],
	['pantry/sides', 'en:instant-mashed-potatoes', 'en:mashed-potatoes', 'en:stuffing-mixes'],
	['pantry/meal-kits', 'en:mexican-dinner-mixes', 'en:dinner-mixes', 'en:meal-kits'],
	['pantry/pickles-olives', 'en:pickled-cucumbers', 'en:pickled-vegetables', 'en:plant-based-pickles', 'en:pickles', 'en:olives'],
	['pantry/spreads', 'en:sweet-spreads'],

	// breakfast
	['breakfast/granola-muesli', 'en:mueslis', 'en:granolas'],
	['breakfast/cereal', 'en:breakfast-cereals'],

	// beverages
	['beverages/coffee', 'en:coffee-capsules', 'en:instant-coffees', 'en:coffee-drinks', 'en:coffees'],
	['beverages/iced-tea', 'en:iced-teas', 'en:tea-based-beverages'],
	['beverages/tea', 'en:tea-bags', 'en:herbal-teas', 'en:green-teas', 'en:teas'],
	['beverages/hot-chocolate', 'en:cocoa-and-chocolate-powders'],
	['beverages/energy', 'en:energy-drinks'],
	['beverages/kombucha', 'en:kombuchas'],
	['beverages/water', 'en:mineral-waters', 'en:spring-waters', 'en:carbonated-waters', 'en:flavored-waters', 'en:coconut-waters', 'en:waters'],
	['beverages/juice', 'en:orange-juices', 'en:apple-juices', 'en:fruit-juices', 'en:juices-and-nectars', 'en:smoothies', 'en:vegetable-juices', 'en:fruit-based-beverages', 'en:plant-based-beverages'],
	['beverages/drink-mixes', 'en:dehydrated-beverages', 'en:instant-beverages'],
	['beverages/soda', 'en:colas', 'en:sodas', 'en:soft-drinks', 'en:lemonade', 'en:carbonated-drinks'],

	// snacks & sweets
	['snacks/cookies', 'en:biscuits', 'en:cookies', 'en:wafers'],
	['sweets/chocolate', 'en:candy-chocolate-bars', 'en:chocolate-candies', 'en:chocolates', 'en:chocolate-eggs', 'en:chocolate-covered-nuts'],
	['sweets/candy/gummies', 'en:gummi-candies', 'en:gummies'],
	['sweets/gum', 'en:chewing-gum'],
	['sweets/candy', 'en:candies', 'en:bonbons'],
	['snacks/bars', 'en:cereal-bars', 'en:energy-bars', 'en:nut-bars', 'en:bars'],
	['snacks/chips', 'en:potato-crisps', 'en:corn-chips', 'en:tortilla-chips', 'en:crisps', 'en:chips'],
	['snacks/popcorn', 'en:popcorn'],
	['snacks/pretzels', 'en:pretzel', 'en:pretzels'],
	['snacks/crackers', 'en:crackers-appetizers', 'en:crackers', 'en:puffed-rice-cakes', 'en:puffed-cereal-cakes', 'en:rice-cakes'],
	['snacks/nuts-seeds', 'en:roasted-nuts', 'en:salted-nuts', 'en:shelled-nuts', 'en:almonds', 'en:cashew-nuts', 'en:peanuts', 'en:pistachios', 'en:sunflower-seeds', 'en:nuts'],
	['snacks/dried-fruit', 'en:dried-fruits', 'en:dates', 'en:raisins'],

	// bakery
	['bakery/cakes', 'en:chocolate-cakes', 'en:muffins', 'en:panettone', 'en:cakes'],
	['bakery/pastries', 'en:croissants', 'en:donuts', 'en:viennoiseries', 'en:sweet-pastries-and-pies', 'en:sweet-pies', 'en:pastries'],
	['bakery/buns-rolls', 'en:hamburger-buns', 'en:hot-dog-buns', 'en:bagels', 'en:rolls'],
	['bakery/wraps-flatbreads', 'en:tortillas', 'en:wheat-flatbreads', 'en:pitas', 'en:wraps', 'en:flatbreads'],
	['bakery/bread', 'en:sliced-breads', 'en:white-breads', 'en:wholemeal-breads', 'en:wheat-breads', 'en:special-breads', 'en:brioches', 'en:breads'],

	// produce (what's left after canned/frozen/dried have claimed theirs)
	['produce/mushrooms', 'en:fresh-mushrooms', 'en:mushrooms'],
	['produce/herbs', 'en:fresh-herbs'],
	['produce/fruit', 'en:fresh-fruits', 'en:apples', 'en:bananas', 'en:berries', 'en:citrus', 'en:tropical-fruits', 'en:fruits'],
	['produce/vegetables', 'en:fresh-vegetables', 'en:leaf-vegetables', 'en:spinachs', 'en:potatoes', 'en:peppers', 'en:fresh-tomatoes', 'en:prepared-vegetables', 'en:vegetables'],

	// department-level catch-alls, last
	['beverages', 'en:beverages'],
	['sweets', 'en:confectioneries'],
	['dairy-eggs', 'en:dairies'],
	['pantry/condiments', 'en:condiments', 'en:sauces'],
	['pantry/spreads', 'en:spreads'],
	['bakery', 'en:biscuits-and-cakes'],
	['snacks', 'en:salty-snacks', 'en:salted-snacks', 'en:appetizers', 'en:sweet-snacks', 'en:snacks'],
];

// Attributes attached to category nodes and inherited by their children
// (longest matching prefix wins, null clears an inherited value).
//   storage: where it's kept → storage:<value>
//   prep:    effort to eat   → prep:<value>
//   blocks:  'vegetarian' | 'vegan'. Diet tags the aisle can't support.
//            Catches OFF data errors like a beef jerky analysed as "vegan".
export const NODES = {
	'frozen': { storage: 'frozen', prep: 'cook' },
	'frozen/ice-cream': { prep: 'ready-to-eat', blocks: 'vegan' },
	'frozen/fruit': { prep: 'ready-to-eat' },
	'frozen/meals': { prep: 'heat-and-eat' },
	'frozen/pizza': { prep: 'heat-and-eat' },
	'frozen/seafood': { blocks: 'vegetarian' },
	'frozen/meat': { blocks: 'vegetarian' },

	'prepared': { storage: 'refrigerated', prep: 'ready-to-eat' },
	'prepared/meals': { prep: 'heat-and-eat' },
	'prepared/pizza': { prep: 'heat-and-eat' },
	'prepared/fresh-pasta': { prep: 'cook' },

	'dairy-eggs': { storage: 'refrigerated', prep: 'ready-to-eat', blocks: 'vegan' },
	'dairy-eggs/plant-milk': { storage: null, blocks: null },
	'dairy-eggs/yogurt/plant-based': { blocks: null },
	'dairy-eggs/cheese/plant-based': { blocks: null },
	'dairy-eggs/butter': { prep: null, blocks: null }, // margarine lives here
	'dairy-eggs/cream': { prep: null, blocks: null },
	'dairy-eggs/milk': { prep: null },
	'dairy-eggs/eggs': { prep: 'cook' },

	'meat': { storage: 'refrigerated', prep: 'cook', blocks: 'vegetarian' },
	'meat/alternatives': { blocks: null },
	'meat/deli': { prep: 'ready-to-eat' },
	'seafood': { storage: 'refrigerated', prep: 'cook', blocks: 'vegetarian' },
	'seafood/smoked': { prep: 'ready-to-eat' },

	'pantry': { storage: 'shelf-stable' },
	'pantry/soup': { prep: 'heat-and-eat' },
	'pantry/canned/meals': { prep: 'heat-and-eat' },
	'pantry/canned/beans': { prep: 'heat-and-eat' },
	'pantry/canned/fish': { prep: 'ready-to-eat', blocks: 'vegetarian' },
	'pantry/canned/meat': { blocks: 'vegetarian' },
	'pantry/canned/fruit': { prep: 'ready-to-eat' },
	'pantry/sides': { prep: 'heat-and-eat' },
	'pantry/noodles': { prep: 'cook' },
	'pantry/noodles/instant': { prep: 'heat-and-eat' },
	'pantry/pasta': { prep: 'cook' },
	'pantry/rice-grains': { prep: 'cook' },
	'pantry/legumes': { prep: 'cook' },
	'pantry/spreads/honey': { blocks: 'vegan' },

	'breakfast': { storage: 'shelf-stable', prep: 'ready-to-eat' },
	'breakfast/oats': { prep: 'cook' },
	'snacks': { storage: 'shelf-stable', prep: 'ready-to-eat' },
	'snacks/jerky': { blocks: 'vegetarian' },
	'sweets': { storage: 'shelf-stable', prep: 'ready-to-eat' },
	'bakery': { storage: 'shelf-stable', prep: 'ready-to-eat' },
	'beverages': { storage: 'shelf-stable' },
	'alcohol': { storage: 'shelf-stable' },
	'health': { storage: 'shelf-stable' },
	'baby': { storage: 'shelf-stable' },
	'produce/fruit': { prep: 'ready-to-eat' },
};

// ---------------------------------------------------------------------------
// occasion: OFF's top-level categories are mostly "when do you eat this"
// ---------------------------------------------------------------------------
export const OCCASIONS = [
	['breakfast', 'en:breakfasts'],
	['meal', 'en:meals'],
	['dessert', 'en:desserts'],
	['snack/sweet', 'en:sweet-snacks'],
	['snack/savory', 'en:salty-snacks', 'en:appetizers'],
	['snack', 'en:snacks'],
	['holiday/christmas', 'en:christmas-foods-and-drinks', 'en:christmas-sweets', 'en:christmas-puddings', 'en:panettone'],
	['holiday/easter', 'en:easter-food', 'en:chocolate-eggs'],
	['holiday', 'en:festive-foods'],
];

// ---------------------------------------------------------------------------
// labels / certifications. First matching row per group wins, so a
// USDA-organic product gets "label:organic/usda", not also "label:organic".
// ---------------------------------------------------------------------------
export const LABELS = [
	[
		['organic/usda', 'en:usda-organic'],
		['organic/eu', 'en:eu-organic', 'fr:ab-agriculture-biologique', 'en:ab-agriculture-biologique'],
		['organic/canada', 'en:canada-organic'],
		['organic/soil-association', 'en:soil-association-organic'],
		['organic', 'en:organic'],
	],
	[
		['fair-trade/fairtrade-international', 'en:fairtrade-international'],
		['fair-trade/fair-trade-usa', 'en:fair-trade-usa'],
		['fair-trade', 'en:fair-trade'],
	],
	[
		['sustainable/msc', 'en:sustainable-seafood-msc'],
		['sustainable/asc', 'en:responsible-aquaculture-asc'],
		['sustainable/rainforest-alliance', 'en:rainforest-alliance'],
	],
	[
		['non-gmo/non-gmo-project', 'en:non-gmo-project'],
		['non-gmo', 'en:no-gmos'],
	],
	[['no-added-sugar', 'en:no-added-sugar']],
	[['no-preservatives', 'en:no-preservatives']],
	[['no-artificial-colors', 'en:no-colorings', 'en:no-artificial-colors']],
	[['no-artificial-flavors', 'en:no-artificial-flavors']],
];

export const DIET_LABELS = {
	vegan: ['en:vegan'],
	vegetarian: ['en:vegetarian'],
	'gluten-free': ['en:no-gluten', 'en:gluten-free'],
	'lactose-free': ['en:no-lactose', 'en:lactose-free'],
	kosher: ['en:kosher'],
	halal: ['en:halal'],
};

// allergens_tags → contains:<x>. Only the 14 regulated allergens.
export const ALLERGENS = {
	'en:milk': 'milk', 'en:gluten': 'gluten', 'en:eggs': 'eggs', 'en:soybeans': 'soy',
	'en:nuts': 'tree-nuts', 'en:peanuts': 'peanuts', 'en:fish': 'fish', 'en:crustaceans': 'crustaceans',
	'en:molluscs': 'molluscs', 'en:sesame-seeds': 'sesame', 'en:mustard': 'mustard', 'en:celery': 'celery',
	'en:sulphur-dioxide-and-sulphites': 'sulphites', 'en:lupin': 'lupin',
};

// packaging_shapes_tags → packaging:<x>. Unlisted shapes (lid, seal, film...) are ignored.
export const PACKAGING = {
	'en:can': 'can', 'en:food-can': 'can', 'en:drink-can': 'can', 'en:tin': 'can',
	'en:bottle': 'bottle', 'en:jar': 'jar', 'en:box': 'box', 'en:brick': 'carton', 'en:carton': 'carton',
	'en:bag': 'bag', 'en:pouch': 'pouch', 'en:pouch-flask': 'pouch', 'en:tray': 'tray',
	'en:pot': 'tub', 'en:tub': 'tub', 'en:packet': 'packet', 'en:sachet': 'packet',
	'en:wrapper': 'wrapper', 'en:capsule': 'capsule', 'en:net': 'net',
};

export const NOVA = { 1: 'unprocessed', 2: 'culinary-ingredient', 3: 'processed', 4: 'ultra-processed' };

// ---------------------------------------------------------------------------
// ingredient: the "tomato-forward" facet. A product gets ingredient:<group>/<x>
// when the product name mentions it, or it's a major ingredient
// (>= MAJOR_PERCENT of the recipe, or the first-listed ingredient).
// Ubiquitous things (water, sugar, wheat flour, salt, milk) are deliberately
// absent: they'd match half the store and filter nothing.
// ---------------------------------------------------------------------------
export const MAJOR_PERCENT = 20;

// [group, name, ...extra words]. The name (and its plural) is matched against
// the product name and against OFF ingredient ids (e.g. en:tomato-puree).
export const INGREDIENTS = [
	['vegetable', 'tomato'], ['vegetable', 'potato'], ['vegetable', 'carrot'], ['vegetable', 'onion'],
	['vegetable', 'garlic'], ['vegetable', 'spinach'], ['vegetable', 'broccoli'], ['vegetable', 'cucumber'],
	['vegetable', 'pumpkin', 'squash'], ['vegetable', 'beetroot', 'beet'], ['vegetable', 'kale'],
	['vegetable', 'cabbage'], ['vegetable', 'zucchini', 'courgette'], ['vegetable', 'eggplant', 'aubergine'],
	['vegetable', 'corn', 'sweetcorn', 'maize'], ['vegetable', 'mushroom'], ['vegetable', 'sweet-potato'],
	['fruit', 'apple'], ['fruit', 'banana'], ['fruit', 'orange'], ['fruit', 'lemon'], ['fruit', 'lime'],
	['fruit', 'strawberry'], ['fruit', 'raspberry'], ['fruit', 'blueberry'], ['fruit', 'cherry'],
	['fruit', 'mango'], ['fruit', 'pineapple'], ['fruit', 'peach'], ['fruit', 'pear'], ['fruit', 'grape'],
	['fruit', 'coconut'], ['fruit', 'cranberry'], ['fruit', 'apricot'], ['fruit', 'avocado'],
	['fruit', 'olive'], ['fruit', 'date'], ['fruit', 'fig'], ['fruit', 'raisin'],
	['nut', 'peanut'], ['nut', 'almond'], ['nut', 'hazelnut'], ['nut', 'cashew'], ['nut', 'walnut'],
	['nut', 'pistachio'], ['nut', 'pecan'], ['nut', 'macadamia'],
	['legume', 'chickpea'], ['legume', 'lentil'], ['legume', 'bean'], ['legume', 'pea'], ['legume', 'soy', 'soya', 'tofu'],
	['grain', 'oat'], ['grain', 'rice'], ['grain', 'quinoa'], ['grain', 'barley'], ['grain', 'rye'],
	['meat', 'beef'], ['meat', 'pork', 'ham', 'bacon'], ['meat', 'chicken'], ['meat', 'turkey'],
	['meat', 'lamb'], ['meat', 'duck'],
	['seafood', 'salmon'], ['seafood', 'tuna'], ['seafood', 'shrimp', 'prawn'], ['seafood', 'cod'],
	['seafood', 'sardine'], ['seafood', 'mackerel'], ['seafood', 'crab'],
	['dairy', 'cheese', 'cheddar', 'mozzarella', 'parmesan'], ['dairy', 'yogurt', 'yoghurt'],
	['sweet', 'chocolate', 'cocoa'], ['sweet', 'caramel'], ['sweet', 'honey'], ['sweet', 'vanilla'],
	['sweet', 'maple'],
	['herb-spice', 'basil'], ['herb-spice', 'ginger'], ['herb-spice', 'cinnamon'], ['herb-spice', 'chili', 'chilli', 'jalapeno'],
	['herb-spice', 'curry'], ['herb-spice', 'mint'],
	['drink', 'coffee', 'espresso'], ['drink', 'tea', 'matcha'],
];

// ingredient ids containing these words don't count (peanut oil isn't peanut-forward)
export const INGREDIENT_ID_EXCLUDE = ['oil', 'flavour', 'flavouring', 'flavor', 'flavoring', 'aroma', 'extract',
	'lecithin', 'starch', 'syrup', 'protein', 'fibre', 'fiber', 'powder', 'sugar', 'vinegar'];

// ---------------------------------------------------------------------------
// origin: origins_tags / "made-in-x" labels → origin:<continent>/<country>
// ---------------------------------------------------------------------------
const CONTINENTS = {
	europe: ['france', 'germany', 'spain', 'italy', 'united-kingdom', 'ireland', 'belgium', 'netherlands',
		'switzerland', 'austria', 'portugal', 'poland', 'sweden', 'norway', 'denmark', 'finland', 'iceland',
		'czech-republic', 'slovakia', 'hungary', 'romania', 'bulgaria', 'greece', 'croatia', 'slovenia',
		'serbia', 'luxembourg', 'lithuania', 'latvia', 'estonia', 'ukraine', 'russia', 'cyprus', 'malta'],
	'north-america': ['united-states', 'canada', 'mexico', 'guatemala', 'costa-rica', 'honduras',
		'dominican-republic', 'jamaica', 'cuba', 'panama', 'nicaragua'],
	'south-america': ['brazil', 'argentina', 'chile', 'peru', 'colombia', 'ecuador', 'bolivia', 'uruguay',
		'paraguay', 'venezuela'],
	asia: ['china', 'japan', 'south-korea', 'india', 'thailand', 'vietnam', 'indonesia', 'malaysia',
		'philippines', 'taiwan', 'sri-lanka', 'pakistan', 'bangladesh', 'turkey', 'israel', 'lebanon',
		'iran', 'saudi-arabia', 'united-arab-emirates', 'singapore', 'hong-kong', 'cambodia', 'myanmar'],
	africa: ['morocco', 'tunisia', 'algeria', 'egypt', 'south-africa', 'kenya', 'ivory-coast', 'cote-d-ivoire',
		'ghana', 'senegal', 'madagascar', 'ethiopia', 'nigeria', 'tanzania', 'uganda'],
	oceania: ['australia', 'new-zealand', 'fiji'],
};
export const COUNTRIES = {};
for (const [continent, countries] of Object.entries(CONTINENTS)) {
	for (const c of countries) COUNTRIES[c] = `${continent}/${c}`;
}
export const REGIONS = { 'en:european-union': 'europe', 'en:europe': 'europe', 'en:south-america': 'south-america', 'en:asia': 'asia', 'en:africa': 'africa' };
